import Foundation
import XCTest
@testable import RunnerAnalysisKit

final class RunnerAnalysisEngineTests: XCTestCase {
    func testBreadcrumbsHoldEveryEventAndStageMarkInOrder() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("native/run.log")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent().deletingLastPathComponent()) }
        let engine = RunnerAnalysisEngine(
            pose2D: MarkingProcessor(),
            storage: MemoryStore(),
            clock: FixedClock(),
            breadcrumbs: AnalysisBreadcrumbs(fileURL: url)
        )

        _ = await collect(await engine.analyze(makeRequest()))

        let lines = try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n")
            .map { $0.split(separator: " ", maxSplits: 2).last.map(String.init) ?? "" }
        XCTAssertEqual(Array(lines.prefix(4)), [
            "validating started", "validating completed", "pose2d started", "loading test model",
        ])
        XCTAssertEqual(lines.last.map { $0.hasPrefix("completed completed | ") }, true)
        AnalysisBreadcrumbs.mark("outside a run") // no trail bound: written nowhere
        XCTAssertFalse(try String(contentsOf: url, encoding: .utf8).contains("outside a run"))
    }

    func testSuccessEventOrderAndDiagnosticManifest() async throws {
        let store = MemoryStore()
        let engine = RunnerAnalysisEngine(
            pose2D: ImmediateProcessor(),
            storage: store,
            clock: FixedClock()
        )

        let events = await collect(await engine.analyze(makeRequest()))

        XCTAssertEqual(events.map(\.stage), [
            .validating, .validating, .pose2d, .pose2d, .pose3d,
            .speed, .speed, .gait, .gait, .export, .export, .completed,
        ])
        XCTAssertEqual(events.map(\.sequence), Array(0..<12))
        XCTAssertEqual(events.last?.status, .completed)
        let manifest = await store.manifest
        XCTAssertEqual(manifest?.computeLocation, .local)
        XCTAssertEqual(manifest?.status, .degraded)
        XCTAssertEqual(manifest?.stages.map(\.name), [
            .validating, .pose2d, .pose3d, .speed, .gait, .export,
        ])
        XCTAssertEqual(manifest?.stages.first { $0.name == .pose3d }?.status, .skipped)
        XCTAssertEqual(manifest?.stages.first { $0.name == .speed }?.status, .skipped)
    }

    func testInvalidRequestHasStableFailureSequence() async {
        let engine = RunnerAnalysisEngine(
            pose2D: ImmediateProcessor(),
            storage: MemoryStore(),
            clock: FixedClock()
        )
        var request = makeRequest()
        request.cameras = []

        let events = await collect(await engine.analyze(request))

        XCTAssertEqual(events.map(\.stage), [.validating, .failed])
        XCTAssertEqual(events.map(\.sequence), [0, 1])
        XCTAssertEqual(events.last?.error?.code, "invalid_request")
    }

    func testProcessorFailureHasStableFailureSequence() async {
        let engine = RunnerAnalysisEngine(
            pose2D: FailingProcessor(),
            storage: MemoryStore(),
            clock: FixedClock()
        )

        let events = await collect(await engine.analyze(makeRequest()))

        XCTAssertEqual(events.map(\.stage), [.validating, .validating, .pose2d, .failed])
        XCTAssertEqual(events.map(\.sequence), [0, 1, 2, 3])
        XCTAssertEqual(events.last?.error?.code, "processing_failed")
    }

    func testCancelFinishesWithTypedCancelledFailure() async {
        let processor = SuspendedProcessor()
        let engine = RunnerAnalysisEngine(
            pose2D: processor,
            storage: MemoryStore(),
            clock: FixedClock()
        )
        let stream = await engine.analyze(makeRequest())
        let collector = Task { await collect(stream) }
        await processor.waitUntilStarted()

        await engine.cancel()
        let events = await collector.value

        XCTAssertEqual(events.last?.stage, .failed)
        XCTAssertEqual(events.last?.status, .failed)
        XCTAssertEqual(events.last?.error?.code, "cancelled")
    }

    func testInsufficientStorageKeepsTypedFailureAtEngineBoundary() async {
        let engine = RunnerAnalysisEngine(
            pose2D: ImmediateProcessor(),
            storage: InsufficientStorageStore(),
            clock: FixedClock()
        )

        let events = await collect(await engine.analyze(makeRequest()))

        XCTAssertEqual(events.map(\.stage), [
            .validating, .validating, .pose2d, .pose2d, .pose3d,
            .speed, .speed, .gait, .gait, .export, .failed,
        ])
        XCTAssertEqual(events.last?.error?.code, "insufficient_storage")
        XCTAssertEqual(events.last?.error?.retriable, true)
    }

    func testThreeDimensionalProcessorRunsBeforeExportAndIsStored() async throws {
        let store = MemoryStore()
        let engine = RunnerAnalysisEngine(
            pose2D: ImmediateProcessor(),
            pose3D: Immediate3DProcessor(),
            storage: store,
            clock: FixedClock()
        )

        let events = await collect(await engine.analyze(makeRequest()))

        XCTAssertEqual(events.map(\.stage), [
            .validating, .validating, .pose2d, .pose2d,
            .pose3d, .pose3d, .speed, .speed, .gait, .gait,
            .export, .export, .completed,
        ])
        let storedPose3D = await store.pose3D
        XCTAssertNotNil(storedPose3D)
        let manifest = await store.manifest
        XCTAssertEqual(manifest?.stages.first { $0.name == .pose3d }?.status, .completed)
        // Total time is the runner's time from the kinematics, never the processing time.
        let kinematics = await store.kinematics
        XCTAssertEqual(
            manifest?.summary.totalTimeSeconds,
            kinematics?.runTimeSeconds(fpsByCamera: [0: 60]) ?? 0
        )
    }

    /// Server's rules read the joints as the model found them; 3D and angles get them repaired.
    func testFootJumpsOfALongJumpAreRepairedForThe3DStageOnly() async throws {
        let ankle = ServerAlignedGaitProcessor.JointIndex.leftAnkle
        var frames = FootJumpRepairTests.run()
        let there = frames[3].joints[ankle].y
        frames[3].joints[ankle].y = frames[3].joints[ServerAlignedGaitProcessor.JointIndex.leftKnee].y
        let store = MemoryStore()
        let pose3D = Recording3DProcessor()
        let engine = RunnerAnalysisEngine(
            pose2D: ImmediateProcessor(frames: frames), pose3D: pose3D, storage: store, clock: FixedClock()
        )

        _ = await collect(await engine.analyze(makeRequest(.longJump)))

        let seen = await pose3D.frames
        XCTAssertEqual(try XCTUnwrap(seen.dropFirst(3).first).joints[ankle].y, there, accuracy: 10)
        let stored = await store.pose2D
        XCTAssertEqual(stored?.frames, frames)
    }

    func testManifestRecordsModelsFrom2DAnd3DResults() async throws {
        let store = MemoryStore()
        let engine = RunnerAnalysisEngine(
            pose2D: ImmediateProcessor(models: [yoloModel, hrnetModel]),
            pose3D: Immediate3DProcessor(models: [motionModel]),
            storage: store,
            clock: FixedClock()
        )

        _ = await collect(await engine.analyze(makeRequest()))

        let manifest = await store.manifest
        XCTAssertEqual(manifest?.engine.models, [yoloModel, hrnetModel, motionModel])
    }
}

private let yoloModel = AnalysisModelDescriptor(name: "yolo26l", sha256: String(repeating: "1", count: 64))
private let hrnetModel = AnalysisModelDescriptor(
    name: "HRNetRunnerWholeBody23",
    sha256: String(repeating: "2", count: 64),
    computeUnits: "cpu_and_neural_engine"
)
private let motionModel = AnalysisModelDescriptor(
    name: "MotionAGFormerSmall81",
    sha256: String(repeating: "3", count: 64),
    computeUnits: "all"
)

private func makeRequest(_ kind: AnalysisKind = .running) -> AnalysisRequest {
    AnalysisRequest(
        requestID: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!,
        analysisKind: kind,
        cameras: [
            AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "/tmp/input.mov",
                    sha256: String(repeating: "a", count: 64),
                    fps: 60,
                    width: 1920,
                    height: 1080,
                    frameCount: 120,
                    rotationDegrees: 0
                )
            ),
        ]
    )
}

private func collect(_ stream: AsyncStream<AnalysisEvent>) async -> [AnalysisEvent] {
    var result: [AnalysisEvent] = []
    for await event in stream { result.append(event) }
    return result
}

private struct MarkingProcessor: Analysis2DProcessing {
    func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        AnalysisBreadcrumbs.mark("loading test model")
        return try await ImmediateProcessor().process(request: request)
    }
}

private struct ImmediateProcessor: Analysis2DProcessing {
    var frames: [Pose2DFrame] = []
    var models: [AnalysisModelDescriptor] = []
    func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        Analysis2DResult(frames: frames, durationSeconds: 0, models: models)
    }
}

private struct FailingProcessor: Analysis2DProcessing {
    struct ExpectedFailure: Error {}
    func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        throw ExpectedFailure()
    }
}

private struct Immediate3DProcessor: Analysis3DProcessing {
    var models: [AnalysisModelDescriptor] = []
    func process(pose2D: Analysis2DResult, request: AnalysisRequest) async throws -> Analysis3DResult {
        Analysis3DResult(frames: [], angles: [], durationSeconds: 1.5, models: models)
    }
}

private actor Recording3DProcessor: Analysis3DProcessing {
    private(set) var frames: [Pose2DFrame] = []

    func process(pose2D: Analysis2DResult, request: AnalysisRequest) async throws -> Analysis3DResult {
        frames = pose2D.frames
        return Analysis3DResult(frames: [], angles: [], durationSeconds: 0)
    }
}

private actor SuspendedProcessor: Analysis2DProcessing {
    private var started = false

    func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        started = true
        while !Task.isCancelled { await Task.yield() }
        throw CancellationError()
    }

    func waitUntilStarted() async {
        while !started { await Task.yield() }
    }
}

private actor MemoryStore: AnalysisResultStoring {
    private(set) var manifest: AnalysisResultManifest?
    private(set) var pose2D: Analysis2DResult?
    private(set) var pose3D: Analysis3DResult?
    private(set) var kinematics: AnalysisKinematicsResult?

    func finalize(
        manifest: AnalysisResultManifest,
        pose2D: Analysis2DResult,
        pose3D: Analysis3DResult?,
        kinematics: AnalysisKinematicsResult?,
        gait: AnalysisGaitResult?,
        resourceSampler: AnalysisResourceSampler?
    ) async throws -> StoredAnalysisResult {
        self.manifest = manifest
        self.pose2D = pose2D
        self.pose3D = pose3D
        self.kinematics = kinematics
        return StoredAnalysisResult(
            bundleURL: URL(fileURLWithPath: "/tmp/analysis-result"),
            manifest: manifest
        )
    }
}

private struct InsufficientStorageStore: AnalysisResultStoring {
    func finalize(
        manifest: AnalysisResultManifest,
        pose2D: Analysis2DResult,
        pose3D: Analysis3DResult?,
        kinematics: AnalysisKinematicsResult?,
        gait: AnalysisGaitResult?,
        resourceSampler: AnalysisResourceSampler?
    ) async throws -> StoredAnalysisResult {
        throw RunnerAnalysisError.insufficientStorage(requiredBytes: 2, availableBytes: 1)
    }
}

private struct FixedClock: AnalysisClock {
    func now() -> Date { Date(timeIntervalSince1970: 1_700_000_000) }
}
