import CoreML
import CoreVideo
import Foundation
import Vision

import CoreImage

/// One person box from the detector, in **source-frame pixels**.
struct Detection {
    var box: BBox
    var confidence: Double
}

/// Upstream person detector for S0 (prescan) and S2 (per-frame gate).
/// One instance is shared by both stages (規劃書 §03 / §04).
protocol PersonDetector: AnyObject {
    /// Detect people in `frame`. `frameSize` is the source pixel size.
    /// Implementations run at `config.detectorImageSize`; boxes are mapped back to source pixels.
    func detect(_ frame: CVPixelBuffer, frameSize: CGSize) async throws -> [Detection]
    /// Load weights / warm the graph.
    func warmUp() async
}

extension PersonDetector {
    /// A box the runner may be: confident enough, tall enough, inside the lane region.
    func qualifies(_ detection: Detection, config: Config) -> Bool {
        detection.confidence >= config.detectorConf
            && detection.box.height >= config.minBoxHeight
            && (config.regionOfInterest?.contains(detection.box) ?? true)
    }

    /// Pick the runner: the qualifying box nearest a hint (previous tracked centre),
    /// else the tallest. `nil` if none qualifies (S2 gate fails / prescan miss).
    func pickRunner(
        _ detections: [Detection],
        near hint: BBox?,
        frameSize: CGSize,
        config: Config,
        preferNearestStart: Bool = false
    ) -> Detection? {
        let qualifying = detections.filter { qualifies($0, config: config) }
        guard !qualifying.isEmpty else { return nil }
        if preferNearestStart, let region = config.regionOfInterest {
            return qualifying.min {
                abs(region.projection($0.box) ?? .infinity)
                    < abs(region.projection($1.box) ?? .infinity)
            }
        }
        if let hint {
            let bestByIoU = qualifying.max { $0.box.iou(hint) < $1.box.iou(hint) }
            let bestIoU = bestByIoU?.box.iou(hint) ?? 0
            if bestIoU >= config.trackerMinIoU {
                return bestByIoU
            }

            guard let bestByDistance = qualifying.min(by: {
                $0.box.centerDistance(to: hint) < $1.box.centerDistance(to: hint)
            }) else {
                return nil
            }

            let frameDiagonal = hypot(frameSize.width, frameSize.height)
            let maxDistance = frameDiagonal * config.trackerMaxCenterDistanceRatio
            return bestByDistance.box.centerDistance(to: hint) <= maxDistance ? bestByDistance : nil
        }
        return qualifying.max { $0.box.height < $1.box.height }
    }
}

// MARK: - YOLO26 (Core ML)

/// A bundled `yolo26<scale>.mlpackage` run through Vision, decoded by `YOLOEnd2EndDecoder`.
///
/// Same model, same Vision aspect-fit resize and same box arithmetic as the UltralyticsYOLO
/// package this replaces, so the boxes are the same. That package also drew every frame into
/// an annotated `UIImage` (`predictOnImage` -> `drawYOLODetections`) that nothing read, and
/// compiled the `.mlpackage` again on every load; this goes through `CompiledModelCache`.
final class YOLO26Detector: PersonDetector {
    /// Built once off the caller's task, then only used by this detector's sequential calls.
    private struct Loaded: @unchecked Sendable {
        var request: VNCoreMLRequest
        var decoder: YOLOEnd2EndDecoder
    }

    private let scale: DetectorModel
    private let config: Config
    private let modelURL: URL
    private var loaded: Loaded?
    private var loadTask: Task<Loaded, Error>?

    init(scale: DetectorModel, config: Config) throws {
        guard let name = scale.mlpackageName else {
            throw RunnerPoseError.detectorUnavailable(scale)
        }
        DebugLog.mark("YOLO init: locating \(name)")
        self.scale = scale
        self.config = config
        self.modelURL = try ModelResources.locate(name).url
        DebugLog.mark("YOLO init: model path \(self.modelURL.path)")
    }

    func warmUp() async {
        DebugLog.mark("YOLO warmUp: begin")
        _ = try? await load()
        DebugLog.mark("YOLO warmUp: end")
    }

    func detect(_ frame: CVPixelBuffer, frameSize: CGSize) async throws -> [Detection] {
        let start = Date()
        let model = try await load()
        let image = CIImage(cvPixelBuffer: frame)
        try VNImageRequestHandler(ciImage: image, options: [:]).perform([model.request])
        guard let output = (model.request.results as? [VNCoreMLFeatureValueObservation])?
            .first?.featureValue.multiArrayValue else { return [] }
        let boxes = Self.decode(output, with: model.decoder, imageSize: image.extent.size)
        let frameRect = CGRect(origin: .zero, size: frameSize)
        let detections: [Detection] = boxes.compactMap { box in
            guard box.classIndex == 0 else { return nil }  // COCO class 0: person
            let rect = CGRect(x: box.x1, y: box.y1, width: box.x2 - box.x1, height: box.y2 - box.y1)
                .standardized.intersection(frameRect)
            guard rect.width > 0, rect.height > 0 else { return nil }
            return Detection(
                box: BBox(x1: rect.minX, y1: rect.minY, x2: rect.maxX, y2: rect.maxY),
                confidence: Double(box.confidence)
            )
        }
        DebugLog.mark(
            "YOLO detect: end boxes=\(boxes.count) persons=\(detections.count) ms=\(Int(Date().timeIntervalSince(start) * 1000))"
        )
        return detections
    }

    /// Reads `[1, N, 6]` through its strides. Non-Float32 outputs go through the subscript
    /// as contiguous values, as the package did.
    static func decode(_ output: MLMultiArray, with decoder: YOLOEnd2EndDecoder, imageSize: CGSize) -> [YOLOEnd2EndDecoder.Box] {
        let shape = output.shape.map(\.intValue)
        guard shape.count == 3 else { return [] }
        let (rows, fields) = (shape[1], shape[2])
        if output.dataType == .float32 {
            let strides = output.strides.map(\.intValue)
            return output.withUnsafeBufferPointer(ofType: Float.self) { values in
                decoder.decode(rows: rows, fields: fields, imageWidth: imageSize.width, imageHeight: imageSize.height) {
                    values[$0 * strides[1] + $1 * strides[2]]
                }
            }
        }
        return decoder.decode(rows: rows, fields: fields, imageWidth: imageSize.width, imageHeight: imageSize.height) {
            output[$0 * fields + $1].floatValue
        }
    }

    private func load() async throws -> Loaded {
        if let loaded { return loaded }
        if let loadTask { return try await loadTask.value }
        let url = modelURL
        let scale = scale
        let computeUnits = config.detectorComputeUnits ?? config.computeUnits
        let confidence = Float(config.detectorConf)
        let task = Task.detached(priority: .userInitiated) { () throws -> Loaded in
            DebugLog.mark("YOLO load: begin")
            do {
                let configuration = MLModelConfiguration()
                configuration.computeUnits = computeUnits
                let model = try MLModel(contentsOf: try CompiledModelCache.url(for: url), configuration: configuration)
                guard let input = model.modelDescription.inputDescriptionsByName.values
                    .compactMap(\.imageConstraint).first,
                    let outputShape = model.modelDescription.outputDescriptionsByName.values
                    .compactMap({ $0.multiArrayConstraint?.shape.map(\.intValue) }).first,
                    outputShape.count == 3, outputShape[2] >= 5, outputShape[2] < outputShape[1] else {
                    throw RunnerPoseError.detectorUnavailable(scale)  // not a YOLO26 end-to-end export
                }
                let request = VNCoreMLRequest(model: try VNCoreMLModel(for: model))
                request.imageCropAndScaleOption = .scaleFit
                DebugLog.mark("YOLO load: success")
                return Loaded(
                    request: request,
                    decoder: YOLOEnd2EndDecoder(
                        modelWidth: input.pixelsWide,
                        modelHeight: input.pixelsHigh,
                        confidenceThreshold: confidence
                    )
                )
            } catch let error as RunnerPoseError {
                throw error
            } catch {
                DebugLog.mark("YOLO load: failure \(error)")
                throw RunnerPoseError.modelLoadFailed(scale.rawValue, underlying: error)
            }
        }
        loadTask = task
        defer { loadTask = nil }
        let model = try await task.value
        loaded = model
        return model
    }
}

// MARK: - Apple Vision (optional comparison; free, no AGPL)

@available(iOS 15.0, macOS 12.0, *)
final class VisionHumanDetector: PersonDetector {
    private let config: Config
    init(config: Config) { self.config = config }

    func warmUp() async {}

    func detect(_ frame: CVPixelBuffer, frameSize: CGSize) async throws -> [Detection] {
        let start = Date()
        DebugLog.mark("Vision detect: begin frameSize=\(Int(frameSize.width))x\(Int(frameSize.height))")
        return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[Detection], Error>) in
            let request = VNDetectHumanRectanglesRequest { req, err in
                if let err { cont.resume(throwing: err); return }
                let obs = (req.results as? [VNHumanObservation]) ?? []
                let dets: [Detection] = obs.map { o in
                    // Vision boxes: normalised, origin bottom-left. Convert to top-left pixels.
                    let r = VNImageRectForNormalizedRect(o.boundingBox,
                                                         Int(frameSize.width), Int(frameSize.height))
                    let box = BBox(x1: r.minX,
                                   y1: frameSize.height - r.maxY,
                                   x2: r.maxX,
                                   y2: frameSize.height - r.minY)
                    return Detection(box: box, confidence: Double(o.confidence))
                }
                DebugLog.mark(
                    "Vision detect: end persons=\(dets.count) ms=\(Int(Date().timeIntervalSince(start) * 1000))"
                )
                cont.resume(returning: dets)
            }
            request.upperBodyOnly = false
            let handler = VNImageRequestHandler(cvPixelBuffer: frame, options: [:])
            do { try handler.perform([request]) } catch { cont.resume(throwing: error) }
        }
    }
}

// MARK: - factory

enum DetectorFactory {
    static func make(_ config: Config) throws -> PersonDetector {
        switch config.detectorModel {
        case .visionHuman:
            if #available(iOS 15.0, macOS 12.0, *) { return VisionHumanDetector(config: config) }
            throw RunnerPoseError.detectorUnavailable(.visionHuman)
        default:
            return try YOLO26Detector(scale: config.detectorModel, config: config)
        }
    }
}
