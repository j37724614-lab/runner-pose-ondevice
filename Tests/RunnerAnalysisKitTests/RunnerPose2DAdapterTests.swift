import CoreMedia
import XCTest
import RunnerPoseKit
@testable import RunnerAnalysisKit

final class RunnerPose2DAdapterTests: XCTestCase {
    func testModelKeyChangesWithWhatBuildsTheModelsNotWithTheProgressCallback() {
        let base = Config()
        var withCallback = base
        withCallback.progressHandler = { _ in }
        var otherDetector = base
        otherDetector.detectorModel = .yolo26l1280
        var otherThreshold = base
        otherThreshold.detectorConf = 0.45

        XCTAssertEqual(RunnerPose2DAdapter.modelKey(base), RunnerPose2DAdapter.modelKey(withCallback))
        XCTAssertNotEqual(RunnerPose2DAdapter.modelKey(base), RunnerPose2DAdapter.modelKey(otherDetector))
        XCTAssertNotEqual(RunnerPose2DAdapter.modelKey(base), RunnerPose2DAdapter.modelKey(otherThreshold))
    }

    func testRunningUsesMobileOneOnEverySecondFrameAndLongJumpKeepsServersModel() throws {
        let running = RunnerPose2DAdapter.appConfig(for: .running)
        XCTAssertEqual(running.poseModelID, PoseModelCatalog.runningModelID)
        XCTAssertEqual(running.detectorCadence, 2)

        let longJump = RunnerPose2DAdapter.appConfig(for: .longJump)
        XCTAssertEqual(longJump.poseModelID, PoseModelCatalog.serverModelID)
        XCTAssertEqual(longJump.detectorCadence, 1)

        // Both video kinds are filmed 16:9 (`DetectorModel.forFrames`).
        XCTAssertEqual(running.detectorModel, .yolo26lWide)
        XCTAssertEqual(longJump.detectorModel, .yolo26lWide)

        // Both need Server's leg fix: without it swapped legs reach 3D and gait.
        for config in [running, longJump] {
            let spec = try PoseModelCatalog.runnableSpec(named: config.poseModelID)
            XCTAssertTrue(spec.legIdentityKalmanEnabled, spec.id)
            XCTAssertFalse(spec.legIdentityDPEnabled, spec.id)
        }
    }

    func testBuildsRunnerRegionFromCalibrationAnchorLines() throws {
        let calibration = AnalysisCalibration(
            startLine: [AnalysisPoint(x: 100, y: 200), AnalysisPoint(x: 80, y: 400)],
            endLine: [AnalysisPoint(x: 500, y: 180), AnalysisPoint(x: 520, y: 420)],
            roiX: [80, 520],
            roiY: [180, 420]
        )

        let region = try XCTUnwrap(RunnerPose2DAdapter.regionOfInterest(from: calibration))

        XCTAssertEqual(region.points, [
            RunnerRegionPoint(x: 100, y: 200),
            RunnerRegionPoint(x: 500, y: 180),
            RunnerRegionPoint(x: 520, y: 420),
            RunnerRegionPoint(x: 80, y: 400),
        ])
    }

    func testMapsRunnerPoseWithoutLosingFrameIdentityOrCoordinates() {
        let pose = RunnerPose(
            frameIndex: 42,
            timestamp: CMTime(value: 7, timescale: 2),
            bbox: BBox(x1: 10, y1: 20, x2: 110, y2: 220),
            joints: JointName.allCases.map {
                Joint(name: $0, x: Double($0.rawValue), y: Double($0.rawValue + 1), score: 0.9)
            },
            valid: true,
            bboxExtrapolated: true
        )

        let frame = RunnerPose2DAdapter.contractFrame(pose, cameraIndex: 3)

        XCTAssertEqual(frame.cameraIndex, 3)
        XCTAssertEqual(frame.sourceFrame, 42)
        XCTAssertEqual(frame.timestampSeconds, 3.5)
        XCTAssertEqual(frame.bbox, Pose2DBoundingBox(x1: 10, y1: 20, x2: 110, y2: 220))
        XCTAssertEqual(frame.joints.count, 23)
        XCTAssertEqual(frame.joints[22], Pose2DJoint(x: 22, y: 23, score: 0.9))
        XCTAssertTrue(frame.valid)
        XCTAssertTrue(frame.bboxExtrapolated)
    }

    func testMapsInvalidFrameWithNoBoxOrJoints() {
        let pose = RunnerPose(
            frameIndex: 8,
            timestamp: .zero,
            bbox: nil,
            joints: [],
            valid: false,
            bboxExtrapolated: false
        )

        let frame = RunnerPose2DAdapter.contractFrame(pose, cameraIndex: 0)

        XCTAssertNil(frame.bbox)
        XCTAssertTrue(frame.joints.isEmpty)
        XCTAssertFalse(frame.valid)
    }
}
