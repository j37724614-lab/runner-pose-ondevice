import Foundation

/// Which way the runner moves relative to the calibrated start and end lines.
///
/// The record and upload pages name calibration points by where they sit on the screen, so the
/// start line (points 1 and 4) is always the image-left end of the marked stretch. When the
/// athlete runs right to left, tracking would see them "before the start line" on every frame
/// and keep no frame at all ("MotionAGFormer received no valid WholeBody23 frames", iPad
/// 2026-12-21). The Server turns such a camera around in `core/tracking/run_direction.py`
/// (`auto` mode); this is the on-device counterpart, decided from the prescan's detections so
/// it costs no extra model pass.
enum RunDirection {
    /// The fraction of the start-to-end distance the runner must cover, moving backwards, before
    /// the lines are swapped. Below it (a runner standing still, or too few hits) the clicked
    /// direction is kept.
    static let minimumTravelFraction = 0.2

    /// True when the sampled runner positions move from the end line towards the start line.
    /// `samples` holds, per prescan hit, the frame and the runner's projection along the track
    /// (0 at the start line, `pixelSpan` at the end line).
    static func runsAgainstLines(
        _ samples: [(frame: Int, projection: Double)],
        pixelSpan: Double
    ) -> Bool {
        guard samples.count >= 3, pixelSpan > 0 else { return false }
        let n = Double(samples.count)
        let meanFrame = samples.reduce(0) { $0 + Double($1.frame) } / n
        let meanProjection = samples.reduce(0) { $0 + $1.projection } / n
        var covariance = 0.0
        var variance = 0.0
        for sample in samples {
            let dx = Double(sample.frame) - meanFrame
            covariance += dx * (sample.projection - meanProjection)
            variance += dx * dx
        }
        guard variance > 0 else { return false }
        let slope = covariance / variance
        let frames = samples.map(\.frame)
        let travel = slope * Double(frames.max()! - frames.min()!)
        return travel <= -minimumTravelFraction * pixelSpan
    }
}

public extension RunnerRegionOfInterest {
    /// The same region with its start and end lines swapped, so projection grows the other way.
    /// Points are `[start₀, end₀, end₁, start₁]`; the start line is `points[0]`–`points[3]`.
    var reversed: RunnerRegionOfInterest {
        guard points.count >= 4 else { return self }
        return RunnerRegionOfInterest(
            points: [points[1], points[0], points[3], points[2]],
            preRollPixels: preRollPixels,
            endRollPixels: endRollPixels
        )
    }
}
