import CoreML
import CoreVideo
import Foundation

/// Runs a Core ML SimCC image model with embedded normalization.
final class CoreMLSimCCPoseEstimator: PoseEstimator {
    let modelID: String
    let loadSeconds: TimeInterval
    private let model: MLModel
    private let spec: PoseModelSpec
    private let features: PoseModelSpec.CoreMLSection

    init(spec: PoseModelSpec, computeUnits: MLComputeUnits) throws {
        guard let features = spec.coreml else {
            throw PoseModelSpecError.notRunnableOnDevice(spec.id)
        }
        let start = Date()
        let resource = try ModelResources.locate(features.resourceName)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = computeUnits
        do {
            let url = resource.needsCompile ? try MLModel.compileModel(at: resource.url) : resource.url
            model = try MLModel(contentsOf: url, configuration: configuration)
        } catch {
            throw RunnerPoseError.modelLoadFailed(features.resourceName, underlying: error)
        }
        self.spec = spec
        self.features = features
        modelID = spec.id
        loadSeconds = Date().timeIntervalSince(start)
    }

    func warmUp() async {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            nil, spec.input.width, spec.input.height, kCVPixelFormatType_32BGRA, nil, &buffer
        )
        guard status == kCVReturnSuccess, let buffer else { return }
        _ = try? predictOutput(crop: buffer)
    }

    func predictOutput(crop: CVPixelBuffer) throws -> PoseModelOutput {
        let input = try MLDictionaryFeatureProvider(dictionary: [
            features.inputName: MLFeatureValue(pixelBuffer: crop)
        ])
        let output = try model.prediction(from: input)
        guard let xName = features.outputNames["simcc_x"],
              let yName = features.outputNames["simcc_y"],
              let x = output.featureValue(for: xName)?.multiArrayValue,
              let y = output.featureValue(for: yName)?.multiArrayValue else {
            throw KeypointDecoderError.shapeMismatch("missing SimCC outputs for \(modelID)")
        }
        return .simcc(x: x, y: y)
    }
}
