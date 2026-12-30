import CoreML
import CoreVideo
import Foundation

/// Finds the runner's outline in frames of a video with a person segmentation model (YOLO26-seg).
///
/// yolo26l-seg at 384 x 384, on iPad (3) 7 ms a frame, against Server's sand marks with yolo26x-seg:
/// 1.1 cm off on average on 15 stored jumps, no landing lost (2026-12-30). Smaller models lose the foot
/// in the sand now and then; iOS' own person segmentation takes flying sand for the runner.
public actor RunnerSegmenter {
    /// A frame to look at.
    public struct Look: Sendable, Equatable {
        public var frame: Int
        /// When the video shows it, as the 2D stage read it.
        public var seconds: Double
        /// The tracked runner; nil when it is not known where the runner is.
        public var box: BBox?

        public init(frame: Int, seconds: Double, box: BBox?) {
            self.frame = frame
            self.seconds = seconds
            self.box = box
        }
    }

    static let resourceName = "yolo26l-seg_384"

    private let model: MLModel
    private let side: Int
    private let input: CVPixelBuffer

    public init() throws {
        let name = Self.resourceName
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .cpuAndNeuralEngine
        do {
            model = try MLModel(
                contentsOf: CompiledModelCache.url(for: ModelResources.locate(name).url), configuration: configuration
            )
        } catch let error as RunnerPoseError {
            throw error
        } catch {
            throw RunnerPoseError.modelLoadFailed(name, underlying: error)
        }
        guard let size = model.modelDescription.inputDescriptionsByName["image"]?.imageConstraint else {
            throw Self.unexpected("its input is no image")
        }
        side = size.pixelsWide
        var buffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        CVPixelBufferCreate(nil, side, side, kCVPixelFormatType_32BGRA, attributes, &buffer)
        guard let buffer else { throw Self.unexpected("no memory for its input") }
        input = buffer
    }

    /// The runner in every one of `looks`, frames of `video` in the order they are shown.
    public func outlines(in video: URL, looks: [Look]) async throws -> RunnerOutlines {
        var size = (width: 0, height: 0)
        var frames: [Int: RunnerOutlines.Frame] = [:]
        try await VideoFrameReader.forEachFrame(url: video, shownAt: looks.map(\.seconds)) { index, picture in
            size = (CVPixelBufferGetWidth(picture), CVPixelBufferGetHeight(picture))
            let look = looks[index]
            guard let box = look.box,
                  let roi = OutlineMath.region(around: box, width: size.width, height: size.height) else { return }
            let mask = try runner(in: picture, roi: roi, box: box)
            frames[look.frame] = .init(frame: look.frame, roi: roi, runs: mask.map(OutlineMath.runs))
        }
        return RunnerOutlines(
            width: size.width, height: size.height,
            frames: looks.map { frames[$0.frame] ?? .init(frame: $0.frame, roi: [0, 0, 0, 0], runs: nil) }
        )
    }

    private func runner(in picture: CVPixelBuffer, roi: [Int], box: BBox) throws -> [Bool]? {
        let (width, height) = (roi[2] - roi[0], roi[3] - roi[1])
        let letterbox = draw(picture, roi: roi)
        let result = try model.prediction(
            from: MLDictionaryFeatureProvider(dictionary: ["image": MLFeatureValue(pixelBuffer: input)])
        )
        // The outputs have generated names: boxes with coefficients [1, 300, 38], prototypes [1, 32, 96, 96].
        let outputs = result.featureNames.compactMap { result.featureValue(for: $0)?.multiArrayValue }
        guard let rows = outputs.first(where: { $0.shape.count == 3 }),
              let planes = outputs.first(where: { $0.shape.count == 4 }),
              rows.dataType == .float32, planes.dataType == .float32,
              rows.shape[2] == 38, rows.strides[2] == 1, planes.shape[1] == 32, planes.strides[3] == 1
        else { throw Self.unexpected("its outputs are not a segmentation's") }
        return rows.withUnsafeBytes { rowBytes in
            planes.withUnsafeBytes { planeBytes in
                let row = rowBytes.bindMemory(to: Float.self).baseAddress!
                let plane = planeBytes.bindMemory(to: Float.self).baseAddress!
                let rowStride = rows.strides[1].intValue
                let inROI = BBox(
                    x1: box.x1 - Double(roi[0]), y1: box.y1 - Double(roi[1]),
                    x2: box.x2 - Double(roi[0]), y2: box.y2 - Double(roi[1])
                )
                guard let runner = OutlineMath.runner(
                    in: row, count: rows.shape[1].intValue, rowStride: rowStride, letterbox: letterbox,
                    width: width, height: height, runnerBox: inROI
                ) else { return nil }
                return OutlineMath.mask(
                    coefficients: row + runner.row * rowStride + 6, prototypes: plane,
                    planeStride: planes.strides[1].intValue, rowStride: planes.strides[2].intValue,
                    side: planes.shape[3].intValue, width: width, height: height, box: runner.box
                )
            }
        }
    }

    private func draw(_ picture: CVPixelBuffer, roi: [Int]) -> OutlineMath.Letterbox {
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        CVPixelBufferLockBaseAddress(input, [])
        defer {
            CVPixelBufferUnlockBaseAddress(input, [])
            CVPixelBufferUnlockBaseAddress(picture, .readOnly)
        }
        return OutlineMath.drawLetterbox(
            CVPixelBufferGetBaseAddress(picture)!.assumingMemoryBound(to: UInt8.self),
            rowBytes: CVPixelBufferGetBytesPerRow(picture), roi: roi,
            into: CVPixelBufferGetBaseAddress(input)!.assumingMemoryBound(to: UInt8.self),
            rowBytes: CVPixelBufferGetBytesPerRow(input), side: side
        )
    }

    private static func unexpected(_ what: String) -> RunnerPoseError {
        .modelLoadFailed(resourceName, underlying: CocoaError(.featureUnsupported, userInfo: [
            NSLocalizedDescriptionKey: what,
        ]))
    }
}
