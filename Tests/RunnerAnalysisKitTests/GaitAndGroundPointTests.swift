import Foundation
import XCTest
@testable import RunnerAnalysisKit

final class GaitAndGroundPointTests: XCTestCase {
    func testGroundPointStabilizerRepairsSingleTightShiftedBox() throws {
        var frames = (0..<7).map { index in
            frame(
                sourceFrame: index,
                bbox: Pose2DBoundingBox(
                    x1: Double(100 + index * 10), y1: 100,
                    x2: Double(180 + index * 10), y2: 300
                )
            )
        }
        frames[3].bbox = Pose2DBoundingBox(x1: 155, y1: 180, x2: 175, y2: 260)

        let result = GroundPointStabilizer.stabilize(frames: frames)
        let repaired = try XCTUnwrap(result[3])

        XCTAssertEqual(repaired.x, 170, accuracy: 0.001)
        XCTAssertEqual(repaired.bottomY, 300, accuracy: 0.001)
        XCTAssertTrue(repaired.repaired)
        XCTAssertEqual(repaired.confidence, 0.25, accuracy: 0.001)
    }

    func testGaitProcessorDetectsAlternatingTouchdownsAndMetricSteps() throws {
        let fps = 60.0
        let touchdownFrames = [12, 24, 36, 48, 60, 72]
        let frames = (0..<84).map { index -> Pose2DFrame in
            var joints = baselineJoints(x: 100 + Double(index) * 6)
            // Both feet at the body's x, so every step is the same length: with the left foot always
            // 36 px behind the right, every other step would move 36 px and Server merges a
            // touchdown that close to the previous one (touchdown.py `_dedupe_short_contacts`).
            for joint in [15, 17, 18, 19] { joints[joint].x += 18 }
            for joint in [16, 20, 21, 22] { joints[joint].x -= 18 }
            for touchdown in touchdownFrames {
                let distance = abs(index - touchdown)
                let pulse = max(0, 36 - Double(distance * distance) * 9)
                if touchdownFrames.firstIndex(of: touchdown)!.isMultiple(of: 2) {
                    joints[15].y += pulse
                    joints[17].y += pulse
                    joints[18].y += pulse
                    joints[19].y += pulse
                } else {
                    joints[16].y += pulse
                    joints[20].y += pulse
                    joints[21].y += pulse
                    joints[22].y += pulse
                }
            }
            return Pose2DFrame(
                cameraIndex: 0,
                sourceFrame: index,
                timestampSeconds: Double(index) / fps,
                bbox: Pose2DBoundingBox(
                    x1: 60 + Double(index) * 6, y1: 100,
                    x2: 160 + Double(index) * 6, y2: 360
                ),
                joints: joints,
                valid: true,
                bboxExtrapolated: false
            )
        }
        let request = AnalysisRequest(
            analysisKind: .running,
            cameras: [AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "/tmp/gait.mov",
                    sha256: String(repeating: "a", count: 64),
                    fps: fps,
                    width: 1920,
                    height: 1080,
                    frameCount: frames.count,
                    rotationDegrees: 0
                ),
                calibration: AnalysisCalibration(
                    startLine: [AnalysisPoint(x: 100, y: 250), AnalysisPoint(x: 100, y: 350)],
                    endLine: [AnalysisPoint(x: 700, y: 250), AnalysisPoint(x: 700, y: 350)],
                    distanceM: 12
                )
            )]
        )

        let result = try ServerAlignedGaitProcessor().process(
            pose2D: Analysis2DResult(frames: frames, durationSeconds: 1.4),
            kinematics: nil,
            request: request
        )

        XCTAssertGreaterThanOrEqual(result.steps.steps.count, 5)
        XCTAssertNotNil(result.steps.averageCadenceSPM)
        XCTAssertNotNil(result.steps.averageStepLengthM)
        XCTAssertTrue(result.steps.steps.dropFirst().allSatisfy { $0.stepLengthM != nil })
        XCTAssertTrue(result.contactEvents.contains { $0.eventType == .toeOff })
        XCTAssertEqual(
            Array(result.steps.steps.prefix(4).map(\.foot)),
            [.left, .right, .left, .right]
        )
    }

    func testTemporalLegIdentityRecordsOneFrameSwap() throws {
        var frames: [Pose2DFrame] = []
        for index in 0..<12 {
            var joints = baselineJoints(x: 200 + Double(index))
            if index == 6 {
                for pair in [(11, 12), (13, 14), (15, 16), (17, 20), (18, 21), (19, 22)] {
                    joints.swapAt(pair.0, pair.1)
                }
            }
            frames.append(Pose2DFrame(
                cameraIndex: 0,
                sourceFrame: index,
                timestampSeconds: Double(index) / 60,
                bbox: Pose2DBoundingBox(x1: 150, y1: 100, x2: 280, y2: 340),
                joints: joints,
                valid: true,
                bboxExtrapolated: false
            ))
        }
        let request = AnalysisRequest(
            analysisKind: .running,
            cameras: [AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "/tmp/swap.mov",
                    sha256: String(repeating: "b", count: 64),
                    fps: 60,
                    width: 1920,
                    height: 1080,
                    frameCount: frames.count,
                    rotationDegrees: 0
                )
            )]
        )

        let result = try ServerAlignedGaitProcessor().process(
            pose2D: Analysis2DResult(frames: frames, durationSeconds: 0.2),
            kinematics: nil,
            request: request
        )

        XCTAssertEqual(result.legIdentityFrames.first { $0.sourceFrame == 6 }?.swapped, true)
        XCTAssertEqual(result.legIdentityFrames.first { $0.sourceFrame == 6 }?.reason, .temporalDP)

        let modelWithNativeLegIdentity = try ServerAlignedGaitProcessor().process(
            pose2D: Analysis2DResult(frames: frames, durationSeconds: 0.2, legIdentityDPEnabled: false),
            kinematics: nil,
            request: request
        )
        let retained = try XCTUnwrap(modelWithNativeLegIdentity.legIdentityFrames.first { $0.sourceFrame == 6 })
        XCTAssertFalse(retained.swapped)
        XCTAssertEqual(retained.leftSource, .detectedLeft)
        XCTAssertEqual(retained.rightSource, .detectedRight)
    }

    /// Session 37d03be0, frames 22-46 as Mix B gave them on the iPad. At frame 26 the model labels
    /// the airborne foot left and the planted foot right for one frame. Server takes the lower
    /// ankle per frame before low-passing, which no left/right label can disturb; low-passing each
    /// ankle first smeared that frame into two touchdowns (24 and 28) and flipped every later foot.
    func testOneFrameLegSwapDoesNotSplitATouchdown() throws {
        let left: [(Double, Double)] = [
            (1101.7, 420.1), (1085.4, 423.4), (1067.2, 431.4), (1059.7, 434.3), (1074.5, 410.6),
            (1054.1, 438.3), (1053.9, 438.4), (1052.8, 436.2), (1044.9, 429.0), (1036.6, 422.5),
            (1015.5, 412.9), (1001.1, 408.7), (978.3, 406.6), (966.3, 409.3), (942.7, 415.8),
            (926.3, 419.0), (902.9, 424.2), (891.7, 428.3), (881.4, 433.3), (878.7, 434.6),
            (878.0, 434.6), (877.5, 433.9), (873.7, 429.9), (866.2, 424.6), (851.0, 413.8),
        ]
        let right: [(Double, Double)] = [
            (1129.7, 434.0), (1125.1, 430.3), (1112.7, 420.8), (1099.6, 414.5), (1054.8, 436.7),
            (1061.8, 410.5), (1038.4, 416.0), (1024.5, 417.9), (1000.8, 425.0), (986.6, 428.8),
            (972.2, 431.5), (967.1, 434.1), (965.0, 437.1), (964.2, 435.5), (962.0, 433.2),
            (958.6, 430.5), (948.3, 421.1), (937.6, 414.0), (915.3, 406.6), (899.0, 405.8),
            (871.8, 413.3), (858.4, 411.3), (836.3, 418.4), (819.1, 421.6), (799.9, 425.5),
        ]
        let fps = 24.0
        let frames = zip(left, right).enumerated().map { offset, ankles -> Pose2DFrame in
            var joints = baselineJoints(x: (ankles.0.0 + ankles.1.0) / 2)
            joints[15] = Pose2DJoint(x: ankles.0.0, y: ankles.0.1, score: 0.9)
            joints[16] = Pose2DJoint(x: ankles.1.0, y: ankles.1.1, score: 0.9)
            for (joint, ankle) in [(17, 15), (18, 15), (19, 15), (20, 16), (21, 16), (22, 16)] {
                joints[joint] = Pose2DJoint(x: joints[ankle].x, y: joints[ankle].y + 2, score: 0.9)
            }
            let sourceFrame = 22 + offset
            return Pose2DFrame(
                cameraIndex: 0,
                sourceFrame: sourceFrame,
                timestampSeconds: Double(sourceFrame) / fps,
                bbox: Pose2DBoundingBox(x1: 800, y1: 350, x2: 1130, y2: 440),
                joints: joints,
                valid: true,
                bboxExtrapolated: false
            )
        }
        let corners = [
            AnalysisPoint(x: 152.2919708029198, y: 415.7664233576642),
            AnalysisPoint(x: 1047.3576642335765, y: 429.7810218978102),
            AnalysisPoint(x: 1172.5547445255474, y: 450.3357664233577),
            AnalysisPoint(x: 3.7372262773722653, y: 440.99270072992704),
        ]
        let request = AnalysisRequest(
            analysisKind: .running,
            cameras: [AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "/tmp/37d03be0.mp4",
                    sha256: String(repeating: "c", count: 64),
                    fps: fps,
                    width: 1280,
                    height: 720,
                    frameCount: 173,
                    rotationDegrees: 0
                ),
                calibration: AnalysisCalibration(
                    startLine: [corners[0], corners[3]],
                    endLine: [corners[1], corners[2]],
                    distanceM: 20,
                    homographyImagePoints: corners,
                    homographyWorldPointsM: [
                        AnalysisPoint(x: 0, y: 0), AnalysisPoint(x: 20, y: 0),
                        AnalysisPoint(x: 20, y: 2.64), AnalysisPoint(x: 0, y: 2.64),
                    ]
                )
            )]
        ).turningAround(cameraIndices: [0])

        let result = try ServerAlignedGaitProcessor().process(
            pose2D: Analysis2DResult(frames: frames, durationSeconds: 1, legIdentityDPEnabled: false),
            kinematics: nil,
            request: request
        )

        XCTAssertEqual(result.steps.steps.map(\.sourceFrame), [27, 34, 42])
    }
}

private func frame(sourceFrame: Int, bbox: Pose2DBoundingBox) -> Pose2DFrame {
    Pose2DFrame(
        cameraIndex: 0,
        sourceFrame: sourceFrame,
        timestampSeconds: Double(sourceFrame) / 60,
        bbox: bbox,
        joints: [],
        valid: true,
        bboxExtrapolated: false
    )
}

private func baselineJoints(x: Double) -> [Pose2DJoint] {
    var joints = Array(repeating: Pose2DJoint(x: x, y: 200, score: 0.95), count: 23)
    joints[11] = Pose2DJoint(x: x - 10, y: 220, score: 0.95)
    joints[12] = Pose2DJoint(x: x + 10, y: 220, score: 0.95)
    joints[13] = Pose2DJoint(x: x - 14, y: 260, score: 0.95)
    joints[14] = Pose2DJoint(x: x + 14, y: 260, score: 0.95)
    joints[15] = Pose2DJoint(x: x - 18, y: 300, score: 0.95)
    joints[16] = Pose2DJoint(x: x + 18, y: 300, score: 0.95)
    joints[17] = Pose2DJoint(x: x - 10, y: 302, score: 0.90)
    joints[18] = Pose2DJoint(x: x - 14, y: 302, score: 0.90)
    joints[19] = Pose2DJoint(x: x - 22, y: 303, score: 0.90)
    joints[20] = Pose2DJoint(x: x + 26, y: 302, score: 0.90)
    joints[21] = Pose2DJoint(x: x + 22, y: 302, score: 0.90)
    joints[22] = Pose2DJoint(x: x + 14, y: 303, score: 0.90)
    return joints
}
