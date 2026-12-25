import CoreML
import CoreVideo
import Foundation
import XCTest
@testable import RunnerPoseKit

/// The pose worker runs the model one crop at a time even when called from many tasks at once
/// (HRNet reuses one output buffer between predictions), and each caller gets its own crop's
/// keypoints back.
final class PoseWorkerTests: XCTestCase {
    func testRunsOneCropAtATimeAndAnswersEachCaller() async throws {
        let spec = try PoseModelCatalog.spec(named: PoseModelCatalog.serverModelID)
        let estimator = FakeEstimator()
        let worker = PoseWorker(estimator: estimator, decoder: CenterDecoder(count: 26), spec: spec)
        let crop = try makeCrop()

        let answers = try await withThrowingTaskGroup(of: (Int, PoseWorker.Output).self) { group in
            for frame in 0..<8 {
                // The decoder echoes the crop centre, so each answer says which crop it came from.
                let warp = CropWarp.WarpInfo(center: SIMD2(Double(frame), 0), scale: SIMD2(1, 1),
                                             forward: .init(a: 1, b: 0, tx: 0, c: 0, d: 1, ty: 0))
                let job = PoseWorker.Job(frameIndex: frame, crop: crop, warp: warp)
                group.addTask { (frame, try await worker.pose(job)) }
            }
            var answers: [Int: PoseWorker.Output] = [:]
            for try await (frame, output) in group { answers[frame] = output }
            return answers
        }

        XCTAssertEqual(estimator.peakConcurrent, 1, "the model never runs two crops at once")
        XCTAssertEqual(estimator.calls, 8)
        for frame in 0..<8 {
            let joints = try XCTUnwrap(answers[frame]).joints
            let mapped = zip(joints, spec.canonicalIndices).filter { $0.1 != nil }.map { $0.0 }
            XCTAssertFalse(mapped.isEmpty)
            XCTAssertTrue(mapped.allSatisfy { $0.x == Double(frame) }, "frame \(frame) got another crop's keypoints")
        }
    }

    func testModelErrorReachesTheCaller() async throws {
        struct ModelFailure: Error {}
        let spec = try PoseModelCatalog.spec(named: PoseModelCatalog.serverModelID)
        let estimator = FakeEstimator(failure: ModelFailure())
        let worker = PoseWorker(estimator: estimator, decoder: CenterDecoder(count: 26), spec: spec)
        let warp = CropWarp.WarpInfo(center: .zero, scale: SIMD2(1, 1),
                                     forward: .init(a: 1, b: 0, tx: 0, c: 0, d: 1, ty: 0))
        do {
            _ = try await worker.pose(.init(frameIndex: 0, crop: try makeCrop(), warp: warp))
            XCTFail("the model's error should reach the caller")
        } catch is ModelFailure {
        }
    }

    private func makeCrop() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, 4, 4, kCVPixelFormatType_32BGRA, nil, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw XCTSkip("no pixel buffer: \(status)") }
        return buffer
    }
}

/// A pose model that takes a few milliseconds and records how many crops it ran at once.
private final class FakeEstimator: PoseEstimator, @unchecked Sendable {
    let modelID = "fake"
    let loadSeconds: TimeInterval = 0
    private let failure: Error?
    private let lock = NSLock()
    private var running = 0
    private(set) var peakConcurrent = 0
    private(set) var calls = 0

    init(failure: Error? = nil) {
        self.failure = failure
    }

    func warmUp() async {}

    func predictOutput(crop: CVPixelBuffer) throws -> PoseModelOutput {
        lock.withLock {
            running += 1
            calls += 1
            peakConcurrent = max(peakConcurrent, running)
        }
        defer { lock.withLock { running -= 1 } }
        Thread.sleep(forTimeInterval: 0.003)
        if let failure { throw failure }
        let array = try MLMultiArray(shape: [1], dataType: .float32)
        return .simcc(x: array, y: array)
    }
}

/// Every keypoint at the crop centre the job was made with.
private struct CenterDecoder: KeypointDecoder {
    let count: Int

    func decode(_ output: PoseModelOutput, center: SIMD2<Double>, scale: SIMD2<Double>) throws -> [NativeKeypoint] {
        Array(repeating: NativeKeypoint(x: center.x, y: center.y, score: 1), count: count)
    }
}
