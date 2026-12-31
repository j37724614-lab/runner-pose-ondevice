import CoreMedia
import RunnerPoseKit
import XCTest
@testable import RunnerAnalysisKit

/// What a camera found while it filmed is used only when it belongs to the finished recording.
final class LiveCameraPosesTests: XCTestCase {
    /// 180 frames.
    private let recording = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/video_excerpt/key_frame_every_30.mp4")
    private let lines = AnalysisCalibration(
        startLine: [AnalysisPoint(x: 100, y: 200), AnalysisPoint(x: 80, y: 400)],
        endLine: [AnalysisPoint(x: 500, y: 180), AnalysisPoint(x: 520, y: 420)]
    )
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func found(frameCount: Int = 180, size: CGSize? = nil) async throws -> LiveCameraPoses.Found {
        let recorded = try await RunnerPoseEngine.frameSize(of: recording)
        let report = try JSONDecoder().decode(BenchReport.self, from: Data("""
        {"id": "00000000-0000-0000-0000-000000000001", "startedAt": 0, "stages": {}, "thermal": [],
         "conditions": {"detectorModel": "", "detectorCadence": 2, "computeUnits": "", "maxInFlight": 2,
           "videoName": "", "videoFrames": 0, "videoFPS": 60, "deviceModel": "", "osVersion": "", "appBuild": "",
           "startThermalState": "", "startBatteryLevel": -1, "implementationVariant": "", "runIndex": 0,
           "warmupRuns": 0},
         "totals": {"wallClockSeconds": 0, "framesProcessed": 0, "framesSkippedByGate": 0, "validRangeFrames": 0,
           "totalVideoFrames": 0, "effectiveFPS": 0, "modelLoadSeconds": 0, "prescanSeconds": 0,
           "prescanKeptRatio": 0, "detectionFrames": 0, "extrapolatedFrames": 0},
         "memory": {"peakMB": 0, "samplesMB": [], "receivedMemoryWarning": false}}
        """.utf8))
        return LiveCameraPoses.Found(
            poses: [5, 100].map { frame in
                // the parts begin at 10 seconds
                RunnerPose(
                    frameIndex: frame, timestamp: CMTime(value: CMTimeValue(600 + frame), timescale: 60),
                    bbox: BBox(x1: 1, y1: 2, x2: 3, y2: 4), joints: [], valid: true, bboxExtrapolated: false
                )
            },
            report: report, rows: [], frameCount: frameCount,
            frameSize: size ?? recorded, regionOfInterest: RunnerPose2DAdapter.regionOfInterest(from: lines), detector: .yolo26lWide,
            partCount: 4, secondsAfterRecording: 0.2
        )
    }

    private func live(
        _ id: UUID = UUID(), _ find: @escaping @Sendable () async throws -> LiveCameraPoses.Found
    ) -> LiveCameraPoses {
        LiveCameraPoses(requestID: id, video: LiveVideo(partsIn: folder), find)
    }

    private func camera(_ calibration: AnalysisCalibration?) -> AnalysisCamera {
        AnalysisCamera(
            cameraIndex: 1,
            video: AnalysisVideo(
                uri: recording.absoluteString, sha256: "", fps: 60, width: 640, height: 360, frameCount: 180,
                rotationDegrees: 0
            ),
            calibration: calibration
        )
    }

    private func assertUnusable(
        _ expected: LiveCameraPoses.Unusable, _ live: LiveCameraPoses, _ camera: AnalysisCamera,
        detector: DetectorModel = .yolo26lWide, line: UInt = #line
    ) async throws {
        do {
            _ = try await live.poses(for: camera, detector: detector)
            XCTFail("has to be refused", line: line)
        } catch let reason as LiveCameraPoses.Unusable {
            XCTAssertEqual(reason, expected, line: line)
        }
    }

    func testThePosesGetTheTimesOfTheRecording() async throws {
        let found = try await found()
        let poses = try await live { found }.poses(for: camera(lines), detector: .yolo26lWide).poses
        let times = try await RunnerPoseEngine.frameTimes(of: recording)
        XCTAssertEqual(times.count, 180)
        XCTAssertEqual(poses.map(\.frameIndex), [5, 100])
        XCTAssertEqual(poses.map(\.timestamp), [times[5], times[100]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "the parts are removed")
    }

    func testRefusesPosesOfOtherSettingsOrOtherFrames() async throws {
        let found = try await found()
        try await assertUnusable(.otherSettings, live { found }, camera(nil))
        try await assertUnusable(.otherSettings, live { found }, camera(lines), detector: .yolo26l)
        let turned = try await self.found(size: CGSize(width: 9, height: 16))
        try await assertUnusable(.otherSettings, live { turned }, camera(lines))
        let oneLess = try await self.found(frameCount: 179)
        try await assertUnusable(.otherFrames(live: 179, recorded: 180), live { oneLess }, camera(lines))
    }

    func testTheAdapterTakesThemForTheirOwnTakeOnly() async throws {
        let found = try await found()
        let id = UUID()
        func framesUsed(
            _ live: LiveCameraPoses?, id: UUID, kind: AnalysisKind = .longJump, cameras: Int = 1
        ) async throws -> Int? {
            let request = AnalysisRequest(
                requestID: id, analysisKind: kind, cameras: Array(repeating: camera(lines), count: cameras)
            )
            return try await RunnerPose2DAdapter(live: live)
                .foundLive(request.cameras[0], of: request, detector: .yolo26lWide)?.frameCount
        }
        var used = try await framesUsed(live(id) { found }, id: id)
        XCTAssertEqual(used, 180)
        used = try await framesUsed(nil, id: id)
        XCTAssertNil(used)
        used = try await framesUsed(live(id) { found }, id: UUID())
        XCTAssertNil(used, "of another take")
        used = try await framesUsed(live(id) { found }, id: id, kind: .running)
        XCTAssertNil(used)
        used = try await framesUsed(live(id) { found }, id: id, cameras: 2)
        XCTAssertNil(used)
        // whatever goes wrong while filming: the finished video is analysed
        used = try await framesUsed(live(id) { throw LiveVideo.Failure.notRecorded("disk full") }, id: id)
        XCTAssertNil(used)
    }

    func testLettingGoOfItStopsItAndRemovesTheParts() async throws {
        var live: LiveCameraPoses? = live {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw LiveVideo.Failure.incomplete
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertNotNil(live)
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        live = nil
        for _ in 0..<100 where FileManager.default.fileExists(atPath: folder.path) {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testACancelledAnalysisDoesNotStartOverWithTheWholeVideo() async throws {
        let id = UUID()
        let live = live(id) {
            try await Task.sleep(nanoseconds: 60_000_000_000)
            throw LiveVideo.Failure.incomplete
        }
        let request = AnalysisRequest(requestID: id, analysisKind: .longJump, cameras: [camera(lines)])
        let analysis = Task {
            try await RunnerPose2DAdapter(live: live)
                .foundLive(request.cameras[0], of: request, detector: .yolo26lWide)?.frameCount
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        analysis.cancel()
        do {
            _ = try await analysis.value
            XCTFail("cancelled")
        } catch is CancellationError {}
    }
}
