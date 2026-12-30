import Foundation
import RunnerPoseKit
import XCTest
@testable import RunnerAnalysisKit

/// A take analysed by the phones that filmed it, then combined, against the same take analysed by
/// one phone. The two cameras' 2D is what Mix B gave on the iPad for sessions 37d03be0 and
/// fc3e06f7, between 37d03be0's anchors, both turned around.
final class CameraPartTests: XCTestCase {
    private let take = UUID(uuidString: "22222222-2222-2222-2222-222222222222")!
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testCombinedPartsEqualOnePhonesAnalysis() async throws {
        let request = try twoCameras()
        let wholeStore = RecordingStore()
        let whole = await collect(await engine(store: wholeStore).analyze(request))
        XCTAssertEqual(whole.last?.stage, .completed, "\(String(describing: whole.last?.error))")

        // the second camera's part arrives first; its phone's user typed another lane width
        var second = request
        second.kinematicsPolicy.laneWidthM = 5.2
        let parts = [try await part(of: second, camera: 1), try await part(of: request, camera: 0)]
        let combinedStore = RecordingStore()
        let events = await collect(
            await engine(store: combinedStore).combine(partsAt: parts, requestID: take, cameraCount: 2)
        )

        XCTAssertEqual(events.map(\.stage), [
            .validating, .validating, .speed, .speed, .gait, .gait, .export, .export, .completed,
        ])
        let expectedSaved = await wholeStore.saved, combinedSaved = await combinedStore.saved
        let expected = try XCTUnwrap(expectedSaved), combined = try XCTUnwrap(combinedSaved)
        XCTAssertEqual(Set(expected.kinematics?.frames.map(\.cameraIndex) ?? []), [0, 1])
        XCTAssertEqual(Set(expected.gait?.steps.steps.map(\.cameraIndex) ?? []), [0, 1])
        XCTAssertEqual(combined.pose2D.frames, expected.pose2D.frames)
        XCTAssertEqual(combined.pose2D.legIdentityKalmanCSV, expected.pose2D.legIdentityKalmanCSV)
        XCTAssertEqual(combined.pose3D?.frames, expected.pose3D?.frames)
        XCTAssertEqual(combined.pose3D?.angles, expected.pose3D?.angles)
        XCTAssertEqual(combined.kinematics?.frames, expected.kinematics?.frames)
        XCTAssertEqual(combined.gait?.steps, expected.gait?.steps)
        XCTAssertEqual(combined.gait?.contactEvents, expected.gait?.contactEvents)
        XCTAssertEqual(combined.gait?.legIdentityFrames, expected.gait?.legIdentityFrames)
        XCTAssertEqual(combined.manifest.summary, expected.manifest.summary)
        XCTAssertEqual(combined.manifest.warnings, expected.manifest.warnings)
        XCTAssertEqual(combined.manifest.inputVideos, expected.manifest.inputVideos)
        XCTAssertEqual(combined.manifest.engine, expected.manifest.engine)
        XCTAssertEqual(combined.manifest.requestID, take)
        XCTAssertEqual(combined.manifest.stages.map(\.name), expected.manifest.stages.map(\.name))
    }

    func testACameraAnalysesItselfWhateverItsIndex() async throws {
        let request = only(1, of: try twoCameras())
        let events = await collect(await engine().analyzeCamera(request, into: directory))
        XCTAssertEqual(events.map(\.stage), [
            .validating, .validating, .pose2d, .pose2d, .pose3d, .pose3d, .export, .export, .completed,
        ])
        XCTAssertEqual(
            events.last?.message.map { URL(fileURLWithPath: $0).lastPathComponent },
            "\(take.uuidString)-cam1.json"
        )
    }

    func testACameraWithoutTheRunnerFails() async throws {
        let request = only(0, of: try twoCameras())
        let events = await collect(
            await engine(pose2D: StoredPoses(sessions: [:]), pose3D: nil).analyzeCamera(request, into: directory)
        )
        XCTAssertEqual(events.last?.error?.code, "processing_failed")
        XCTAssertEqual(events.last?.error?.message, "No runner was found in this camera's video.")
    }

    func testTheTakeIsNotCombinedWithoutACamera() async throws {
        let request = try twoCameras()
        let first = try await part(of: request, camera: 0)
        let second = try await part(of: request, camera: 1)
        for parts in [[first], [second], [first, first], [first, second, second], []] {
            let error = await combineError(parts)
            XCTAssertEqual(error?.code, "invalid_request", "\(parts.map(\.lastPathComponent))")
        }
    }

    func testPartsOfAnotherTakeOrOtherModelsAreRefused() async throws {
        let request = try twoCameras()
        let first = try await part(of: request, camera: 0)

        var otherTake = request
        otherTake.requestID = UUID()
        let wrongTake = await combineError([first, try await part(of: otherTake, camera: 1)])
        XCTAssertEqual(wrongTake?.message, "Camera 1's part is of another take.")

        let older = AnalysisModelDescriptor(name: "older", sha256: String(repeating: "9", count: 64))
        let wrongModel = await combineError([first, try await part(of: request, camera: 1, models: [older])])
        XCTAssertEqual(wrongModel?.message.contains("other models"), true)
    }

    func testAPartOfANewerFormatAsksForAnUpdate() async throws {
        let first = try await part(of: try twoCameras(), camera: 0)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let newer = directory.appendingPathComponent("newer.json")
        try Data(#"{"format": 2}"#.utf8).write(to: newer)
        let error = await combineError([first, newer])
        XCTAssertEqual(error?.message.contains("update the App"), true)
    }

    /// Server's rules finish a long jump: it gets every frame the model saw, past the end line too,
    /// under the model's own left and right and after the leg and foot fixes, with the 3D made from the latter.
    func testALongJumpsPartHasEveryFrame() async throws {
        var request = only(0, of: try twoCameras())
        request.analysisKind = .longJump
        let events = await collect(await engine().analyzeCamera(request, into: directory))
        XCTAssertEqual(events.map(\.stage), [
            .validating, .validating, .pose2d, .pose2d, .pose3d, .pose3d, .export, .export, .completed,
        ])
        let part = URL(fileURLWithPath: try XCTUnwrap(events.last?.message))
        let stages = try CameraPart.read(from: part).stages
        let detected = try await StoredPoses().process(request: request)
        XCTAssertEqual(stages.stored2D.frames, detected.frames)
        let corrected = FootJumpRepair.repaired(LegIdentityKalman.corrected(detected, request: request))
        XCTAssertNotEqual(corrected.frames, detected.frames)
        XCTAssertEqual(stages.corrected2D.frames, corrected.frames)
        let expected3D = try await PoseDerived3D().process(
            pose2D: corrected, request: request.turningAround(cameraIndices: detected.reversedCameraIndices)
        )
        XCTAssertEqual(stages.pose3D, expected3D)

        let error = await collect(
            await engine().combine(partsAt: [part], requestID: take, cameraCount: 1)
        ).last?.error
        XCTAssertEqual(error?.message, "A long jump is finished by Server.")
    }

    /// The pit camera is marked for the pit, not with start and end lines.
    func testAPitCameraNeedsNoCalibration() async throws {
        var request = only(1, of: try twoCameras())
        request.analysisKind = .longJump
        request.cameras[0].calibration = nil
        let events = await collect(await engine().analyzeCamera(request, into: directory))
        XCTAssertEqual(events.last?.stage, .completed, "\(String(describing: events.last?.error))")
        // a run has no landing, which must not keep it from being analysed
        XCTAssertEqual(events.first { $0.stage == .sync }?.status, .skipped)
    }

    /// Server measures the jump from the landing while the 3D is still being made.
    func testThePitCameraHandsOverTheLandingBesideThe3D() async throws {
        var request = only(1, of: try twoCameras())
        request.analysisKind = .longJump
        request.cameras[0].calibration = nil
        request.cameras[0].video.uri = LandingPartTests.video.path
        let landed = Signal()
        var events: [AnalysisEvent] = []
        // this 3D is not done before the landing is out
        for await event in await engine(
            pose2D: JumpPoses(), pose3D: PoseDerived3D(after: landed), outliner: SquareOutlines()
        ).analyzeCamera(request, into: directory) {
            events.append(event)
            if event.stage == .sync { await landed.send() }
        }
        XCTAssertEqual(events.map(\.sequence), Array(events.indices))
        XCTAssertEqual(events.map(\.stage).filter { $0 != .sync }, [
            .validating, .validating, .pose2d, .pose2d, .pose3d, .pose3d, .export, .export, .completed,
        ])
        let path = try XCTUnwrap(events.first { $0.stage == .sync }?.message)
        XCTAssertEqual(URL(fileURLWithPath: path).lastPathComponent, "\(take.uuidString)-landing.json")
        let part = try JSONDecoder().decode(LandingPart.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(part.frames, SyntheticJump.poses())
        XCTAssertEqual(part.outlines.frames.first?.runs, [1, 2, 1])
        XCTAssertNil(try videoStart(events)) // the landing has it

        // the camera at the runway sees no landing worth sending, but Server needs its frame times
        request.cameras[0].calibration = try twoCameras().cameras[1].calibration
        let runway = await collect(
            await engine(pose2D: JumpPoses(), outliner: SquareOutlines()).analyzeCamera(request, into: directory)
        )
        XCTAssertFalse(runway.contains { $0.stage == .sync })
        XCTAssertEqual(try videoStart(runway), try VideoExcerpt(startOf: LandingPartTests.video))

        // a run is finished by the phones, and a file that is no video does not stop the analysis
        for (kind, video) in [
            (AnalysisKind.running, LandingPartTests.video),
            (.longJump, directory.appendingPathComponent("missing.mov")),
        ] {
            request.analysisKind = kind
            request.cameras[0].video.uri = video.path
            let events = await collect(await engine().analyzeCamera(request, into: directory))
            XCTAssertNil(try videoStart(events), "\(kind)")
        }
    }

    /// The jump is then measured when everything is there.
    func testAFailedOutlineDoesNotStopTheAnalysis() async throws {
        struct NoModel: RunnerOutlining {
            func outlines(in video: URL, looks: [RunnerSegmenter.Look]) async throws -> RunnerOutlines {
                throw RunnerPoseError.modelResourceMissing("model")
            }
        }
        var request = only(1, of: try twoCameras())
        request.analysisKind = .longJump
        request.cameras[0].calibration = nil
        request.cameras[0].video.uri = LandingPartTests.video.path
        for outliner in [NoModel(), nil] {
            let events = await collect(
                await engine(pose2D: JumpPoses(), outliner: outliner).analyzeCamera(request, into: directory)
            )
            XCTAssertEqual(events.last?.stage, .completed)
            XCTAssertEqual(events.filter { $0.stage == .sync }.map(\.status), [.skipped])
        }
    }

    // MARK: Helpers

    /// Of the part a finished analysis wrote, under the name Server's utils/room_take.py reads.
    private func videoStart(_ events: [AnalysisEvent]) throws -> VideoExcerpt? {
        XCTAssertEqual(events.last?.stage, .completed, "\(String(describing: events.last?.error))")
        let part = try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(events.last?.message)))
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: part) as? [String: Any])
        let start = try JSONDecoder().decode(CameraPart.self, from: part).videoStart
        XCTAssertEqual((json["videoStart"] as? [String: Any])?["fileSize"] as? Int, start?.fileSize)
        return start
    }

    private func engine(
        store: RecordingStore = RecordingStore(),
        pose2D: any Analysis2DProcessing = StoredPoses(),
        pose3D: (any Analysis3DProcessing)? = PoseDerived3D(),
        outliner: (any RunnerOutlining)? = nil
    ) -> RunnerAnalysisEngine {
        RunnerAnalysisEngine(pose2D: pose2D, pose3D: pose3D, outliner: outliner, storage: store)
    }

    private func part(
        of request: AnalysisRequest,
        camera: Int,
        models: [AnalysisModelDescriptor] = [mixB]
    ) async throws -> URL {
        let folder = directory.appendingPathComponent(UUID().uuidString)
        let events = await collect(
            await engine(pose2D: StoredPoses(models: models)).analyzeCamera(only(camera, of: request), into: folder)
        )
        XCTAssertEqual(events.last?.stage, .completed, "\(String(describing: events.last?.error))")
        return URL(fileURLWithPath: try XCTUnwrap(events.last?.message))
    }

    private func combineError(_ parts: [URL]) async -> AnalysisFailure? {
        await collect(await engine().combine(partsAt: parts, requestID: take, cameraCount: 2)).last?.error
    }

    private func only(_ camera: Int, of request: AnalysisRequest) -> AnalysisRequest {
        var request = request
        request.cameras = request.cameras.filter { $0.cameraIndex == camera }
        return request
    }

    private func twoCameras() throws -> AnalysisRequest {
        func p(_ x: Double, _ y: Double) -> AnalysisPoint { AnalysisPoint(x: x, y: y) }
        let image = [
            p(152.2919708029198, 415.7664233576642), p(1047.3576642335765, 429.7810218978102),
            p(1172.5547445255474, 450.3357664233577), p(3.7372262773722653, 440.99270072992704),
            p(627.499318938264, 423.2070394558168), p(631.3986017311606, 446.00997791181186),
        ]
        return AnalysisRequest(requestID: take, analysisKind: .running, cameras: [0, 1].map { index in
            AnalysisCamera(
                cameraIndex: index,
                video: AnalysisVideo(
                    uri: "/tmp/cam\(index).mov", sha256: String(repeating: "\(index)", count: 64),
                    fps: 24, width: 1280, height: 720, frameCount: 173, rotationDegrees: 0
                ),
                calibration: AnalysisCalibration(
                    startLine: [image[0], image[3]], endLine: [image[1], image[2]], distanceM: 20,
                    homographyImagePoints: image,
                    homographyWorldPointsM: [p(0, 0), p(20, 0), p(20, 2.64), p(0, 2.64), p(10, 0), p(10, 2.64)]
                )
            )
        })
    }
}

private let mixB = AnalysisModelDescriptor(name: "mixb", sha256: String(repeating: "1", count: 64))

private func collect(_ stream: AsyncStream<AnalysisEvent>) async -> [AnalysisEvent] {
    var result: [AnalysisEvent] = []
    for await event in stream { result.append(event) }
    return result
}

/// Answers each camera with an iPad session's Mix B output, whichever cameras are asked for.
private struct StoredPoses: Analysis2DProcessing {
    var sessions: [Int: String] = [0: "ipad_37d03be0", 1: "ipad_fc3e06f7"]
    var models: [AnalysisModelDescriptor] = [mixB]

    func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        let cases = try LegIdentityKalmanTests.cases()
        var result = Analysis2DResult(
            frames: [], durationSeconds: 1, models: models,
            legIdentityDPEnabled: false, legIdentityKalmanEnabled: true
        )
        for camera in request.cameras {
            guard let name = sessions[camera.cameraIndex] else { continue }
            let session = try XCTUnwrap(cases.first { $0.name == name }, name)
            let (keypoints, boxes) = session.inputs
            result.reversedCameraIndices.insert(camera.cameraIndex)
            result.frames += keypoints.indices.map { offset in
                let joints = keypoints[offset], box = boxes[offset], observed = joints[11].x.isFinite
                return Pose2DFrame(
                    cameraIndex: camera.cameraIndex,
                    sourceFrame: 22 + offset,
                    timestampSeconds: Double(22 + offset) / 24,
                    bbox: Pose2DBoundingBox(x1: box.x1, y1: box.y1, x2: box.x2, y2: box.y2),
                    joints: observed ? joints.map { Pose2DJoint(x: $0.x, y: $0.y, score: 0.9) } : [],
                    valid: observed,
                    bboxExtrapolated: !observed
                )
            }
        }
        return result
    }
}

private struct JumpPoses: Analysis2DProcessing {
    func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        Analysis2DResult(
            frames: SyntheticJump.poses(), durationSeconds: 1, models: [mixB],
            legIdentityDPEnabled: false, legIdentityKalmanEnabled: true
        )
    }
}

/// Something that happens once, to wait for.
private actor Signal {
    private var happened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func send() {
        happened = true
        waiting.forEach { $0.resume() }
        waiting = []
    }

    func wait() async {
        if !happened { await withCheckedContinuation { waiting.append($0) } }
    }
}

/// Stands in for MotionAGFormer: joints that depend on that camera's 2D and lines only.
private struct PoseDerived3D: Analysis3DProcessing {
    var after: Signal?

    func process(pose2D: Analysis2DResult, request: AnalysisRequest) async throws -> Analysis3DResult {
        await after?.wait()
        let startX = Dictionary(uniqueKeysWithValues: request.cameras.map {
            ($0.cameraIndex, $0.calibration?.startLine?[0].x ?? 0)
        })
        let frames = pose2D.frames.filter(\.valid).map { frame in
            Pose3DFrame(
                cameraIndex: frame.cameraIndex,
                sourceFrame: frame.sourceFrame,
                timestampSeconds: frame.timestampSeconds,
                joints: frame.joints.prefix(17).map {
                    Pose3DJoint(x: ($0.x - startX[frame.cameraIndex]!) / 3, y: $0.y / 7, z: 0.1)
                }
            )
        }
        let angles = frames.map {
            AnalysisAngleFrame(
                cameraIndex: $0.cameraIndex, sourceFrame: $0.sourceFrame,
                timestampSeconds: $0.timestampSeconds, valuesDegrees: ["knee": $0.joints[13].x]
            )
        }
        return Analysis3DResult(frames: frames, angles: angles, durationSeconds: 1, warnings: ["3D note"])
    }
}

private actor RecordingStore: AnalysisResultStoring {
    struct Saved {
        var manifest: AnalysisResultManifest
        var pose2D: Analysis2DResult
        var pose3D: Analysis3DResult?
        var kinematics: AnalysisKinematicsResult?
        var gait: AnalysisGaitResult?
    }

    private(set) var saved: Saved?

    func finalize(
        manifest: AnalysisResultManifest,
        pose2D: Analysis2DResult,
        pose3D: Analysis3DResult?,
        kinematics: AnalysisKinematicsResult?,
        gait: AnalysisGaitResult?,
        resourceSampler: AnalysisResourceSampler?
    ) async throws -> StoredAnalysisResult {
        saved = Saved(manifest: manifest, pose2D: pose2D, pose3D: pose3D, kinematics: kinematics, gait: gait)
        return StoredAnalysisResult(bundleURL: URL(fileURLWithPath: "/tmp/analysis-result"), manifest: manifest)
    }
}
