import Foundation
import LongJumpKit

/// What the phone at the pit sends of a long jump before anything else: its 2D poses and the frames
/// around the landing. Server measures the jump from these alone, while the 3D, the other camera and
/// the videos are still on their way. Server's rules decide; this only picks the frames they will
/// want to see.
struct LandingPart: Codable, Sendable {
    /// Raise it when a reader of the old format would misread the new one.
    static let currentFormat = 1

    var format = LandingPart.currentFormat
    /// As the model found them, like keypoints_2d.json.
    var frames: [Pose2DFrame]
    /// The frames `video` can show, besides the first.
    var landing: ClosedRange<Int>
    var video: VideoExcerpt

    /// nil when no landing is seen, or the video's file cannot be taken apart.
    init?(poses: [Pose2DFrame], video url: URL) throws {
        guard let landing = Self.landing(in: poses), let video = try VideoExcerpt(of: url, frames: landing) else {
            return nil
        }
        frames = poses
        self.landing = landing
        self.video = video
    }

    /// `<directory>/<request ID>-landing.json`, replacing an earlier try's.
    func write(into directory: URL, requestID: UUID) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(requestID.uuidString)-landing.json")
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        return url
    }

    /// From a second before the landing until the athlete gets up. Server also looks at the sand just
    /// before the landing, and its rules are newer than LongJumpKit's: the rest of the second is for
    /// a landing they see earlier.
    static func landing(in poses: [Pose2DFrame]) -> ClosedRange<Int>? {
        guard let track = PoseTrack(poses) else { return nil }
        let attempt = track.until(JumpEventDetection.findTrimEnd(track).endIndex)
        guard attempt.count >= minimumFrames,
              let landing = JumpEventDetection.detectJumpEvents(attempt)?.sandLanding,
              let end = attempt.frames.last
        else { return nil }
        let second = Int(track.fps.rounded())
        return max(0, landing - second)...max(landing, end + second / 6)
    }

    private static let minimumFrames = 10
}

private extension PoseTrack {
    /// The frames with a skeleton; nil without at least two at different times.
    init?(_ poses: [Pose2DFrame]) {
        let poses = poses.filter(\.valid)
        guard let first = poses.first, let last = poses.last, last.timestampSeconds > first.timestampSeconds else {
            return nil
        }
        self.init(
            frames: poses.map(\.sourceFrame),
            timestamps: poses.map(\.timestampSeconds),
            jointsXY: poses.map { $0.joints.map { SIMD2($0.x, $0.y) } },
            jointScores: poses.map { $0.joints.map(\.score) },
            jointIndex: Dictionary(uniqueKeysWithValues: AnalysisCoordinateSystem.wholeBody23JointOrder.enumerated().map {
                ($0.element, $0.offset)
            }),
            boxes: poses.map { pose in
                pose.bbox.map { SIMD4($0.x1, $0.y1, $0.x2, $0.y2) } ?? SIMD4(repeating: .nan)
            }
        )
    }
}
