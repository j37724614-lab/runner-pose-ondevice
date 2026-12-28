import XCTest
@testable import RunnerAnalysisKit

final class FootJumpRepairTests: XCTestCase {
    private typealias Index = ServerAlignedGaitProcessor.JointIndex

    /// The case behind the fix (IMG_0016, frame 63): at a touchdown the ankle takes its y from the
    /// other, raised foot and lands beside the knee. Only y is off, so x stays as measured.
    func testAnkleThatTookOneCoordinateFromTheOtherFootIsPutBack() {
        let truth = Self.run()
        var jumped = truth
        jumped[3].joints[Index.leftAnkle].y = truth[3].joints[Index.leftKnee].y
        XCTAssertGreaterThan(Self.distance(jumped[3], truth[3], Index.leftAnkle), 0.10 * Self.height)
        let repaired = Self.repaired(jumped)

        XCTAssertEqual(repaired[3].joints[Index.leftAnkle].x, truth[3].joints[Index.leftAnkle].x)
        XCTAssertLessThan(Self.distance(repaired[3], truth[3], Index.leftAnkle), 0.05 * Self.height)
        Self.assertUnchanged(repaired, truth, except: [3])
    }

    /// A whole foot on the other foot can leave the shank a possible length. The frame stands out
    /// from its neighbours; they are good and must stay.
    func testFootOnTheOtherFootIsPutBackAndItsNeighboursStay() {
        let truth = Self.run()
        var jumped = truth
        for (left, right) in [
            (Index.leftAnkle, Index.rightAnkle), (Index.leftHeel, Index.rightHeel),
            (Index.leftBigToe, Index.rightBigToe), (Index.leftSmallToe, Index.rightSmallToe),
        ] {
            jumped[12].joints[left] = truth[12].joints[right]
        }
        let repaired = Self.repaired(jumped)

        for joint in [Index.leftAnkle, Index.leftHeel, Index.leftBigToe, Index.leftSmallToe] {
            XCTAssertGreaterThan(Self.distance(jumped[12], truth[12], joint), 0.15 * Self.height)
            XCTAssertLessThan(Self.distance(repaired[12], truth[12], joint), 0.05 * Self.height)
        }
        Self.assertUnchanged(repaired, truth, except: [12])
    }

    func testGoodRunIsUnchanged() {
        let truth = Self.run()
        XCTAssertEqual(Self.repaired(truth), truth)
    }

    /// Nothing says where the foot was during a long loss, or before the first good frame.
    func testLongLossAndTheEndsAreLeftAlone() {
        var lost = Self.run()
        for frame in [0, 10, 11, 12, 13] { lost[frame].joints[Index.leftHeel].x += 0.5 * Self.height }
        XCTAssertEqual(Self.repaired(lost), lost)
    }

    // MARK: - A runner at 30 fps

    private static let height = 200.0

    /// Legs swinging in anti-phase, 2.5 strides a second, 8 m/s.
    private static func run() -> [Pose2DFrame] {
        (0..<30).map { frame in
            let hip = Pose2DJoint(x: 100 + 30 * Double(frame), y: 300, score: 0.9)
            var joints = Array(repeating: hip, count: AnalysisCoordinateSystem.wholeBody23JointOrder.count)
            for (knee, ankle, heel, toes, phase) in [
                (Index.leftKnee, Index.leftAnkle, Index.leftHeel, [Index.leftBigToe, Index.leftSmallToe], 0.0),
                (Index.rightKnee, Index.rightAnkle, Index.rightHeel, [Index.rightBigToe, Index.rightSmallToe], Double.pi),
            ] {
                let swing = 2 * Double.pi * 1.25 * Double(frame) / 30 + phase
                let thigh = 0.6 * sin(swing)
                let shank = thigh - 0.7 + 0.5 * cos(swing)
                func add(_ from: Pose2DJoint, _ length: Double, _ angle: Double) -> Pose2DJoint {
                    Pose2DJoint(x: from.x + length * sin(angle), y: from.y + length * cos(angle), score: 0.9)
                }
                joints[knee] = add(hip, 48, thigh)
                joints[ankle] = add(joints[knee], 48, shank)
                joints[heel] = add(joints[ankle], 10, shank - 0.6)
                for toe in toes { joints[toe] = add(joints[ankle], 24, shank + 1.2) }
            }
            return Pose2DFrame(
                cameraIndex: 0, sourceFrame: 40 + frame, timestampSeconds: Double(40 + frame) / 30,
                bbox: Pose2DBoundingBox(x1: hip.x - 50, y1: 210, x2: hip.x + 50, y2: 210 + height),
                joints: joints, valid: true, bboxExtrapolated: false
            )
        }
    }

    private static func repaired(_ frames: [Pose2DFrame]) -> [Pose2DFrame] {
        FootJumpRepair.repaired(Analysis2DResult(frames: frames, durationSeconds: 0)).frames
    }

    private static func distance(_ a: Pose2DFrame, _ b: Pose2DFrame, _ joint: Int) -> Double {
        hypot(a.joints[joint].x - b.joints[joint].x, a.joints[joint].y - b.joints[joint].y)
    }

    private static func assertUnchanged(_ frames: [Pose2DFrame], _ truth: [Pose2DFrame], except: Set<Int>) {
        for index in frames.indices where !except.contains(index) {
            XCTAssertEqual(frames[index], truth[index], "frame \(index)")
        }
    }
}
