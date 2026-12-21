import Foundation

/// The frames Server analyses: those where the runner is on the stretch between the start
/// and end lines. Server's tracker (core/tracking/pass2_render.py, `_track_position_status`)
/// projects the bottom centre of the runner's box onto the start -> end direction. Frames
/// before the start line are skipped; the first frame past the end line ends the camera.
/// A frame without a detection between two kept frames stays, with a box interpolated
/// between its neighbours' and marked as bridged (`_flush_pending_missing`), so speed counts it
/// with Server's 0.7 confidence and the run time includes it. Frames without a detection
/// before the first or after the last kept frame are dropped.
///
/// The 2D stage runs on every frame where it finds the runner, a few before the start line
/// and after the end line included; 3D, speed and gait then saw a different stretch from
/// Server's (session d23fb76e: Local 18-99, Server 23-98).
enum TrackedStretch {
    /// `result` with only the stretch's frames, using `request`'s lines (already turned
    /// around for a runner moving end -> start). Cameras without both lines keep every frame.
    static func trimmed(_ result: Analysis2DResult, request: AnalysisRequest) -> Analysis2DResult {
        var trimmed = result
        trimmed.frames = Dictionary(grouping: result.frames, by: \.cameraIndex)
            .sorted { $0.key < $1.key }
            .flatMap { cameraIndex, frames in
                let calibration = request.cameras.first { $0.cameraIndex == cameraIndex }?.calibration
                guard let stretch = Stretch(calibration: calibration) else { return frames }
                let kept = stretch.keep(frames.sorted { $0.sourceFrame < $1.sourceFrame })
                if let first = kept.first, let last = kept.last {
                    AnalysisBreadcrumbs.mark(
                        "camera \(cameraIndex): analysing source frames \(first.sourceFrame)-\(last.sourceFrame) "
                            + "between the start and end lines (\(frames.count - kept.count) of \(frames.count) dropped)"
                    )
                }
                return kept
            }
        return trimmed
    }

    struct Stretch {
        var startMid: (x: Double, y: Double)
        var direction: (x: Double, y: Double)
        var pixelSpan: Double

        /// nil when a line is missing or the lines' midpoints coincide (Server: no track_roi).
        init?(calibration: AnalysisCalibration?) {
            guard let start = calibration?.startLine, start.count == 2,
                  let end = calibration?.endLine, end.count == 2 else { return nil }
            let startMid = (x: (start[0].x + start[1].x) / 2, y: (start[0].y + start[1].y) / 2)
            let endMid = (x: (end[0].x + end[1].x) / 2, y: (end[0].y + end[1].y) / 2)
            let span = hypot(endMid.x - startMid.x, endMid.y - startMid.y)
            guard span > 0 else { return nil }
            self.startMid = startMid
            direction = (x: (endMid.x - startMid.x) / span, y: (endMid.y - startMid.y) / span)
            pixelSpan = span
        }

        /// Signed pixels along the track from the start line, for the box's bottom centre.
        /// Server truncates detection boxes to integers first (`map(int, boxes[i])`).
        func progress(of box: Pose2DBoundingBox) -> Double {
            let x1 = Double(Int(box.x1)), x2 = Double(Int(box.x2)), y2 = Double(Int(box.y2))
            let ground = (x: (x1 + x2) / 2, y: y2)
            return (ground.x - startMid.x) * direction.x + (ground.y - startMid.y) * direction.y
        }

        /// One camera's frames in source order -> the frames Server would write.
        func keep(_ frames: [Pose2DFrame]) -> [Pose2DFrame] {
            var kept: [Pose2DFrame] = []
            var pending: [Pose2DFrame] = []
            for frame in frames {
                guard frame.valid, let box = frame.bbox else {
                    // No runner: bridged if a later frame on the stretch follows.
                    if !kept.isEmpty { pending.append(frame) }
                    continue
                }
                let along = progress(of: box)
                if along < 0 { continue }
                if along > pixelSpan { break }
                if let previous = kept.last?.bbox {
                    kept += Self.bridged(pending, from: previous, to: box)
                }
                pending.removeAll()
                kept.append(frame)
            }
            return kept
        }

        /// The missed frames between two detections, each given Server's linearly interpolated
        /// box (core/tracking/crop._interpolate_bbox: integer boxes, `np.rint`).
        static func bridged(
            _ missed: [Pose2DFrame],
            from left: Pose2DBoundingBox,
            to right: Pose2DBoundingBox
        ) -> [Pose2DFrame] {
            missed.enumerated().map { offset, frame in
                let ratio = Double(offset + 1) / Double(missed.count + 1)
                func between(_ a: Double, _ b: Double) -> Double {
                    let a = Double(Int(a)), b = Double(Int(b))
                    return (a + ratio * (b - a)).rounded(.toNearestOrEven)
                }
                var frame = frame
                frame.bbox = Pose2DBoundingBox(
                    x1: between(left.x1, right.x1),
                    y1: between(left.y1, right.y1),
                    x2: between(left.x2, right.x2),
                    y2: between(left.y2, right.y2)
                )
                frame.bboxExtrapolated = true
                return frame
            }
        }
    }
}
