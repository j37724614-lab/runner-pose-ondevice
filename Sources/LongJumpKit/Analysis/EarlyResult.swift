import Foundation

/// One frame of the pit camera as the phone's models saw it.
public struct GivenPose: Sendable {
    public var frame: Int
    /// The detected box (x1, y1, x2, y2); nil when the runner was not detected in this frame.
    public var box: SIMD4<Double>?
    /// The joints in the order of `EarlyResult.measure`'s `jointOrder`, in pixels, with their scores.
    public var joints: [SIMD2<Double>]
    public var scores: [Double]
    /// Whether the skeleton is usable; the box counts either way.
    public var valid: Bool

    public init(frame: Int, box: SIMD4<Double>?, joints: [SIMD2<Double>], scores: [Double], valid: Bool) {
        self.frame = frame
        self.box = box
        self.joints = joints
        self.scores = scores
        self.valid = valid
    }
}

/// The distance and the foul of a jump from the pit camera's poses, outlines and first frame alone:
/// core/longjump/early_result.py, which the server runs on the same things when they arrive there.
public enum EarlyResult {
    /// The public result; nil when `outlines` do not cover the landing the rules found.
    ///
    /// - Parameters:
    ///   - poses: in the order of the video.
    ///   - fps: the video's frame rate; a frame's time is its number divided by it.
    public static func measure(
        poses: [GivenPose],
        jointOrder: [String],
        fps: Double,
        firstFrame: PixelImage,
        pit: PitCalibration,
        confirmedLine: ConfirmedTakeoffLine?,
        outlines: RunnerMaskSource
    ) -> JSONObject? {
        let track = asTracked(poses, jointOrder: jointOrder, fps: fps)
        let result = LongJumpAnalysis.analyse(
            fullTrack: track, cameraIndex: nil, firstFrame: firstFrame, pit: alongRun(pit, track),
            confirmedLine: confirmedLine, outlines: outlines)
        let unseen = JSONValue.string("segmentation_unavailable")
        guard result["warnings"]?.arrayValue?.contains(unseen) != true else { return nil }
        return LongJumpAnalysis.publicResult(result)
    }

    /// core/tracking MIN_PERSON_HEIGHT (px): a lower box is somebody in the background.
    static let minPersonHeight = 40.0

    /// early_result._as_tracked: the boxes as the server's full analysis has them.  Whole pixels; a frame
    /// without a detection gets a box between those around it, and the frames before the first and after the
    /// last detection are left out.  Without this the distance can be 20 cm off.
    static func asTracked(_ poses: [GivenPose], jointOrder: [String], fps: Double) -> PoseTrack {
        let detected = poses.compactMap { pose in
            pose.box.map { (frame: pose.frame, box: $0.rounded(.towardZero)) }
        }.filter { $0.box[3] - $0.box[1] >= minPersonHeight }
        var next = 0
        let kept = poses.compactMap { pose -> (pose: GivenPose, box: SIMD4<Double>)? in
            while next < detected.count, detected[next].frame < pose.frame { next += 1 }
            guard next < detected.count else { return nil }
            let after = detected[next]
            if after.frame == pose.frame { return (pose, after.box) }
            guard next > 0 else { return nil }
            let before = detected[next - 1]
            let share = Double(pose.frame - before.frame) / Double(after.frame - before.frame)
            return (pose, (before.box + share * (after.box - before.box)).rounded(.toNearestOrEven))
        }
        .filter(\.pose.valid)
        return PoseTrack(
            frames: kept.map(\.pose.frame),
            timestamps: kept.map { Double($0.pose.frame) / fps },
            jointsXY: kept.map(\.pose.joints),
            jointScores: kept.map(\.pose.scores),
            jointIndex: Dictionary(uniqueKeysWithValues: jointOrder.enumerated().map { ($1, $0) }),
            boxes: kept.map(\.box))
    }

    /// step_events.orient_pit_camera_along_run: the pit's world X turned round when it grows against the run.
    static func alongRun(_ pit: PitCalibration, _ track: PoseTrack) -> PitCalibration {
        guard track.count >= LongJumpAnalysis.minTrackFrames, let homography = try? PitHomography(pit),
              homography.runAxis(toward: track.pitSide()).sign < 0
        else { return pit }
        let ends = homography.xRange.0 + homography.xRange.1
        var turned = pit
        turned.worldPoints = pit.worldPoints.map { SIMD2(ends - $0.x, $0.y) }
        return turned
    }
}
