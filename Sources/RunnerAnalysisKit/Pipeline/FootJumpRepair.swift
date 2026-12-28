import Foundation

/// Puts back ankle, heel and toe points that left their own leg for a frame or two.
///
/// The 2D model reads x and y separately, so when the feet pass each other a point can take one
/// or both coordinates from the other foot: the ankle lands beside the knee, a heel under the
/// other foot. LegIdentityKalman only swaps whole legs or lower legs and leaves these. One such
/// frame at a touchdown moved it by up to 3 frames and the steps around it by 50 cm (30 fps sprint).
///
/// A point is a jump when it is far from where the good frames around it put it and either its
/// bone (knee-ankle, ankle-heel, ankle-toe) has an impossible length or the frame clearly stands
/// out from both its neighbours. The coordinates that are off are interpolated between the good
/// frames: an ankle along its own path, heel and toes with the foot, as vectors from the ankle.
/// Longer losses and the ends of the run are left alone.
public enum FootJumpRepair {
    /// A bone this much shorter or longer than its median length is impossible.
    static let lengthRatio = 0.6...1.5
    /// How far, in runner heights, a point must be from its expected place to be replaced. The
    /// expected place of good points is within 0.08 for 95 % of them at 30 fps.
    static let minimumJump = 0.10
    /// With a possible bone length the point must be this many times further off ...
    static let pathRatio = 1.5
    /// ... and this many times further off its path than the frames next to it. A jump moves its
    /// neighbours' expected places by half of itself, so they must not count as jumps too.
    static let standsOutRatio = 1.5
    /// The most consecutive source frames that are bridged.
    static let longestGap = 3

    /// `pose2D` with the jumps of every camera's runner replaced. Run it after the leg identity fix.
    public static func repaired(_ pose2D: Analysis2DResult) -> Analysis2DResult {
        var result = pose2D
        for camera in Set(pose2D.frames.map(\.cameraIndex)) {
            let indices = pose2D.frames.indices
                .filter {
                    let frame = pose2D.frames[$0]
                    return frame.cameraIndex == camera && frame.valid
                        && frame.joints.count == AnalysisCoordinateSystem.wholeBody23JointOrder.count
                }
                .sorted { pose2D.frames[$0].sourceFrame < pose2D.frames[$1].sourceFrame }
            let heights = indices.compactMap { pose2D.frames[$0].bbox.map { $0.y2 - $0.y1 } }
            guard !heights.isEmpty else { continue }
            let jump = minimumJump * Keypoint2DCleanup.median(heights)
            let sourceFrames = indices.map { pose2D.frames[$0].sourceFrame }
            var joints = indices.map { pose2D.frames[$0].joints }
            // The ankles first: the heel and toes are measured from them.
            for (parent, joint) in bones {
                repair(&joints, joint: joint, parent: parent, sourceFrames: sourceFrames, jump: jump)
            }
            for (index, repaired) in zip(indices, joints) { result.frames[index].joints = repaired }
        }
        return result
    }

    private typealias Point = Keypoint2DCleanup.Point
    private typealias Index = ServerAlignedGaitProcessor.JointIndex
    private static let ankles = [Index.leftAnkle, Index.rightAnkle]
    private static let bones = [
        (Index.leftKnee, Index.leftAnkle), (Index.rightKnee, Index.rightAnkle),
        (Index.leftAnkle, Index.leftHeel), (Index.rightAnkle, Index.rightHeel),
        (Index.leftAnkle, Index.leftBigToe), (Index.rightAnkle, Index.rightBigToe),
        (Index.leftAnkle, Index.leftSmallToe), (Index.rightAnkle, Index.rightSmallToe),
    ]

    private static func repair(
        _ joints: inout [[Pose2DJoint]], joint: Int, parent: Int, sourceFrames: [Int], jump: Double
    ) {
        let points = joints.map { Point($0[joint].x, $0[joint].y) }
        let vectors = joints.indices.map { points[$0] - Point(joints[$0][parent].x, joints[$0][parent].y) }
        let lengths = vectors.map { Keypoint2DCleanup.length($0) }
        let median = lengths.isEmpty ? 0 : Keypoint2DCleanup.median(lengths)
        guard median > 0 else { return }

        // How far each frame is from the middle of the frames next to it, by its own path and by
        // its bone; the smaller one, as a moved parent changes only the bone.
        let offPath = joints.indices.map { t -> Double in
            guard t > 0, t + 1 < joints.count, sourceFrames[t + 1] - sourceFrames[t - 1] == 2 else { return 0 }
            return min(
                Keypoint2DCleanup.distance(points[t], (points[t - 1] + points[t + 1]) / 2),
                Keypoint2DCleanup.distance(vectors[t], (vectors[t - 1] + vectors[t + 1]) / 2)
            )
        }
        let good = joints.indices.map { t -> Bool in
            guard lengthRatio.contains(lengths[t] / median) else { return false }
            guard offPath[t] > pathRatio * jump else { return true }
            return offPath[t] <= standsOutRatio * max(offPath[t - 1], offPath[t + 1])
        }

        for t in joints.indices where !good[t] {
            guard let before = joints.indices[..<t].last(where: { good[$0] }),
                  let after = joints.indices[(t + 1)...].first(where: { good[$0] }),
                  sourceFrames[after] - sourceFrames[before] <= longestGap + 1 else { continue }
            let fraction = Double(sourceFrames[t] - sourceFrames[before])
                / Double(sourceFrames[after] - sourceFrames[before])
            func between(_ values: [Point]) -> Point {
                values[before] + (values[after] - values[before]) * fraction
            }
            let onPath = between(points)
            let onBone = points[t] - vectors[t] + between(vectors)
            guard Keypoint2DCleanup.distance(points[t], onPath) > jump,
                  Keypoint2DCleanup.distance(points[t], onBone) > jump else { continue }
            let expected = ankles.contains(joint) ? onPath : onBone
            if abs(points[t].x - expected.x) > jump / 2 { joints[t][joint].x = expected.x }
            if abs(points[t].y - expected.y) > jump / 2 { joints[t][joint].y = expected.y }
            joints[t][joint].score = min(joints[before][joint].score, joints[after][joint].score)
        }
    }
}
