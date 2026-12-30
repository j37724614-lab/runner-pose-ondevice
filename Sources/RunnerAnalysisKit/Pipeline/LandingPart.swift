import Foundation
import LongJumpKit
import RunnerPoseKit

/// What the phone at the pit sends of a long jump before anything else: its 2D poses, the runner's
/// outlines around the landing and the video's first frame. Server measures the jump from these alone,
/// without a model of its own, while the 3D, the other camera and the videos are still on their way.
/// The phone measures it too, by the same rules (LongJumpKit), and shows that without waiting for Server.
struct LandingPart: Codable, Sendable {
    /// Raise it when a reader of the old format would misread the new one.
    static let currentFormat = 2

    var format = LandingPart.currentFormat
    /// As the model found them, like keypoints_2d.json.
    var frames: [Pose2DFrame]
    var outlines: RunnerOutlines
    /// For the take-off board, which is found in the first frame.
    var video: VideoExcerpt
    /// What this phone measured, like Server's long_jump_result.json; nil without a marked pit, or when the
    /// outlines do not reach as far as the rules look.
    var result: JSONValue?

    /// nil when no landing is seen, or the video's file cannot be taken apart.
    init?(
        poses: [Pose2DFrame],
        camera: AnalysisCamera,
        outliner: any RunnerOutlining,
        firstPicture: @Sendable (URL) async throws -> PixelImage = FirstPicture.read
    ) async throws {
        let url = try RunnerPose2DAdapter.videoURL(from: camera.video.uri)
        guard let landing = Self.landing(in: poses), let video = try VideoExcerpt(startOf: url) else { return nil }
        frames = poses
        outlines = try await outliner.outlines(in: url, looks: Self.looks(at: landing, in: poses))
        self.video = video
        // Server measures it anyway: a picture that cannot be read here must not keep the landing from it.
        if let pit = camera.pit, let picture = try? await firstPicture(url) {
            result = Self.measure(poses, fps: camera.video.fps, pit: pit, outlines: outlines, firstPicture: picture)
        }
    }

    private static func measure(
        _ poses: [Pose2DFrame],
        fps: Double,
        pit: AnalysisPit,
        outlines: RunnerOutlines,
        firstPicture: PixelImage
    ) -> JSONValue? {
        EarlyResult.measure(
            poses: poses.map(GivenPose.init),
            jointOrder: AnalysisCoordinateSystem.wholeBody23JointOrder,
            fps: fps,
            firstFrame: firstPicture,
            pit: PitCalibration(pit),
            confirmedLine: pit.takeoffLine.map {
                ConfirmedTakeoffLine(source: $0.source, points: $0.points.map { SIMD2($0.x, $0.y) })
            },
            outlines: OutlinesByFrame(outlines)
        ).map(JSONValue.object)
    }

    /// `<directory>/<request ID>-landing.json`, replacing an earlier try's.
    func write(into directory: URL, requestID: UUID) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(requestID.uuidString)-landing.json")
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        return url
    }

    /// From a quarter of a second before the landing until the athlete gets up. The rules compare the sand
    /// with how it was in the last 0.18 s before the landing. They look at the poses with whole-pixel boxes
    /// (``EarlyResult``) and so may see the landing some frames from here, which the margins allow for.
    static func landing(in poses: [Pose2DFrame]) -> ClosedRange<Int>? {
        guard let track = PoseTrack(poses) else { return nil }
        let attempt = track.until(JumpEventDetection.findTrimEnd(track).endIndex)
        guard attempt.count >= minimumFrames,
              let landing = JumpEventDetection.detectJumpEvents(attempt)?.sandLanding,
              let end = attempt.frames.last
        else { return nil }
        let second = Int(track.fps.rounded())
        return max(0, landing - second / 4)...max(landing, end + second / 6)
    }

    /// Where the runner is in every one of `frames`. One without a detection gets a box between those of
    /// the detections around it, as on Server.
    static func looks(at frames: ClosedRange<Int>, in poses: [Pose2DFrame]) -> [RunnerSegmenter.Look] {
        let detected = poses.compactMap { pose in
            pose.bboxExtrapolated ? nil : pose.bbox.map { (frame: pose.sourceFrame, box: $0) }
        }
        return poses.filter { frames.contains($0.sourceFrame) }.map { pose in
            var look = RunnerSegmenter.Look(frame: pose.sourceFrame, seconds: pose.timestampSeconds, box: nil)
            if let before = detected.last(where: { $0.frame <= pose.sourceFrame }),
               let after = detected.first(where: { $0.frame >= pose.sourceFrame }) {
                let share = Double(pose.sourceFrame - before.frame) / Double(max(1, after.frame - before.frame))
                func between(_ edge: KeyPath<Pose2DBoundingBox, Double>) -> Double {
                    before.box[keyPath: edge] + (after.box[keyPath: edge] - before.box[keyPath: edge]) * share
                }
                look.box = BBox(x1: between(\.x1), y1: between(\.y1), x2: between(\.x2), y2: between(\.y2))
            }
            return look
        }
    }

    private static let minimumFrames = 10
}

/// The outlines as the rules ask for them: by frame.
private struct OutlinesByFrame: RunnerMaskSource {
    private let frames: [Int: RunnerOutlines.Frame]

    init(_ outlines: RunnerOutlines) {
        frames = Dictionary(outlines.frames.map { ($0.frame, $0) }, uniquingKeysWith: { _, last in last })
    }

    func covers(_ wanted: ClosedRange<Int>) -> Bool { wanted.allSatisfy { frames[$0] != nil } }

    func runnerMask(frame: Int) -> RunnerMask? {
        frames[frame].flatMap { seen in seen.runs.flatMap { RunnerMask(roi: seen.roi, runs: $0) } }
    }
}

private extension GivenPose {
    init(_ pose: Pose2DFrame) {
        self.init(
            frame: pose.sourceFrame,
            box: pose.bboxExtrapolated ? nil : pose.bbox.map { SIMD4($0.x1, $0.y1, $0.x2, $0.y2) },
            joints: pose.joints.map { SIMD2($0.x, $0.y) },
            scores: pose.joints.map(\.score),
            valid: pose.valid
        )
    }
}

private extension PitCalibration {
    init(_ pit: AnalysisPit) {
        self.init(
            imagePoints: pit.imagePoints.map { SIMD2($0.x, $0.y) },
            worldPoints: pit.worldPointsM.map { SIMD2($0.x, $0.y) },
            boardOffsetM: pit.boardOffsetM ?? Self.defaultBoardOffsetM
        )
    }
}

extension PoseTrack {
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
