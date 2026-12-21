import Foundation
import XCTest
@testable import RunnerAnalysisKit

final class RunDirectionOrientationTests: XCTestCase {
    func testTurningAroundSwapsTheLinesAndMirrorsWorldX() {
        let calibration = clickedCalibration()

        let turned = calibration.turnedAround

        XCTAssertEqual(turned.startLine, calibration.endLine)
        XCTAssertEqual(turned.endLine, calibration.startLine)
        XCTAssertEqual(turned.homographyWorldPointsM, [
            AnalysisPoint(x: 10, y: 0), AnalysisPoint(x: 0, y: 0),
            AnalysisPoint(x: 0, y: 1.22), AnalysisPoint(x: 10, y: 1.22),
        ])
        XCTAssertEqual(turned.distanceM, calibration.distanceM)
        XCTAssertEqual(turned.turnedAround, calibration)
    }

    func testCalibrationWithoutLinesIsLeftAlone() {
        let calibration = AnalysisCalibration(
            homographyWorldPointsM: [AnalysisPoint(x: 0, y: 0), AnalysisPoint(x: 10, y: 0)],
            roiX: [0, 100],
            roiY: [0, 100]
        )
        XCTAssertEqual(calibration.turnedAround, calibration)
    }

    func testLaterStagesSeeTheLinesTheTwoDStageTrackedWith() async throws {
        let kinematics = RecordingKinematics()
        let engine = RunnerAnalysisEngine(
            pose2D: ReversingProcessor(),
            kinematics: kinematics,
            storage: DiscardingStore()
        )
        let request = makeRequest(calibration: clickedCalibration())

        for await _ in await engine.analyze(request) {}

        let seen = kinematics.requests.first?.cameras.first?.calibration
        XCTAssertEqual(seen?.startLine, clickedCalibration().endLine)
        XCTAssertEqual(seen?.endLine, clickedCalibration().startLine)
    }
}

private func clickedCalibration() -> AnalysisCalibration {
    AnalysisCalibration(
        startLine: [AnalysisPoint(x: 100, y: 300), AnalysisPoint(x: 90, y: 600)],
        endLine: [AnalysisPoint(x: 1100, y: 300), AnalysisPoint(x: 1110, y: 600)],
        distanceM: 10,
        homographyImagePoints: [
            AnalysisPoint(x: 100, y: 300), AnalysisPoint(x: 1100, y: 300),
            AnalysisPoint(x: 1110, y: 600), AnalysisPoint(x: 90, y: 600),
        ],
        homographyWorldPointsM: [
            AnalysisPoint(x: 0, y: 0), AnalysisPoint(x: 10, y: 0),
            AnalysisPoint(x: 10, y: 1.22), AnalysisPoint(x: 0, y: 1.22),
        ]
    )
}

private func makeRequest(calibration: AnalysisCalibration) -> AnalysisRequest {
    AnalysisRequest(
        analysisKind: .running,
        cameras: [
            AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "/tmp/input.mov",
                    sha256: String(repeating: "a", count: 64),
                    fps: 60,
                    width: 1280,
                    height: 720,
                    frameCount: 120,
                    rotationDegrees: 0
                ),
                calibration: calibration
            ),
        ]
    )
}

private struct ReversingProcessor: Analysis2DProcessing {
    func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        Analysis2DResult(frames: [], durationSeconds: 0, reversedCameraIndices: [0])
    }
}

private final class RecordingKinematics: AnalysisKinematicsProcessing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [AnalysisRequest] = []
    var requests: [AnalysisRequest] { lock.withLock { recorded } }

    func process(pose2D: Analysis2DResult, request: AnalysisRequest) throws -> AnalysisKinematicsResult {
        lock.withLock { recorded.append(request) }
        return AnalysisKinematicsResult(frames: [], durationSeconds: 0)
    }
}

private actor DiscardingStore: AnalysisResultStoring {
    func finalize(
        manifest: AnalysisResultManifest,
        pose2D: Analysis2DResult,
        pose3D: Analysis3DResult?,
        kinematics: AnalysisKinematicsResult?,
        gait: AnalysisGaitResult?,
        resourceSampler: AnalysisResourceSampler?
    ) async throws -> StoredAnalysisResult {
        StoredAnalysisResult(bundleURL: URL(fileURLWithPath: "/tmp/analysis-result"), manifest: manifest)
    }
}
