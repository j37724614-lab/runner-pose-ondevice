import CoreVideo
import Foundation

/// S4 + S5 off the frame loop (規劃書 §04 管線並行): the pose model and its decoder on one serial
/// queue, so the frame loop can read, detect and crop the next frames while a crop is in the model.
///
/// Crops run one at a time in the order they arrive, so the model is never run concurrently, and
/// each output is decoded before the next prediction starts: HRNet writes every prediction into
/// one reused output buffer (`outputBackings`). The keypoints are the ones the sequential loop
/// computes: same crop, same model, same decoder.
final class PoseWorker: @unchecked Sendable {
    /// One crop for the model and where it came from in the source frame.
    struct Job: @unchecked Sendable {
        var frameIndex: Int
        var crop: CVPixelBuffer
        var warp: CropWarp.WarpInfo
    }

    struct Output: Sendable {
        /// WholeBody23 joints in source-frame pixels.
        var joints: [Joint]
        var inferenceMs: Double
        var postprocMs: Double
    }

    private let estimator: any PoseEstimator
    private let decoder: any KeypointDecoder
    private let spec: PoseModelSpec
    private let queue = DispatchQueue(label: "RunnerPoseKit.PoseWorker", qos: .userInitiated)

    init(estimator: any PoseEstimator, decoder: any KeypointDecoder, spec: PoseModelSpec) {
        self.estimator = estimator
        self.decoder = decoder
        self.spec = spec
    }

    func pose(_ job: Job) async throws -> Output {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.run(job) })
            }
        }
    }

    private func run(_ job: Job) throws -> Output {
        DebugLog.mark("Pipeline: frame \(job.frameIndex) \(spec.id) begin")
        let t0 = DispatchTime.now().uptimeNanoseconds
        let prediction = try estimator.predictOutput(crop: job.crop)
        let inferenceMs = StageTimer.elapsedMs(since: t0)
        DebugLog.mark("Pipeline: frame \(job.frameIndex) \(spec.id) end ms=\(Int(inferenceMs))")

        DebugLog.mark("Pipeline: frame \(job.frameIndex) postproc begin")
        let p0 = DispatchTime.now().uptimeNanoseconds
        let native = try decoder.decode(prediction, center: job.warp.center, scale: job.warp.scale)
        let joints = CanonicalJoints.map(native, spec: spec)
        let postprocMs = StageTimer.elapsedMs(since: p0)
        DebugLog.mark("Pipeline: frame \(job.frameIndex) postproc end ms=\(Int(postprocMs))")
        return Output(joints: joints, inferenceMs: inferenceMs, postprocMs: postprocMs)
    }
}
