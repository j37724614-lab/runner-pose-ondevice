import Foundation

/// Which frames of a run come out, decided from the runner's box against the start and end lines.
///
/// Server parity: keep at most the last five frames before the start line, take three frames that
/// advance past it to confirm the start, and end with the first frame that reaches the end line.
/// Until the start is confirmed it is not known which frames come out, so the gate holds them and
/// hands them back, in frame order, once it is. It drops the ones that never will, so work done
/// only on released frames is never wasted. It holds at most seven frames (five before the line,
/// two unconfirmed past it): give it crops, not source frames.
///
/// Without a region there are no lines, and every frame is released at once.
struct StartEndGate<Frame> {
    private static var preRollLimit: Int { 5 }
    private static var framesToConfirmStart: Int { 3 }

    private let region: RunnerRegionOfInterest?
    private var preRoll: [Frame] = []
    private var pastStart: [(projection: Double, frame: Frame)] = []

    /// The runner is confirmed past the start line; from here each admitted frame is released.
    private(set) var hasStarted: Bool
    /// The runner reached the end line; nothing is released any more.
    private(set) var hasEnded = false

    init(region: RunnerRegionOfInterest?) {
        self.region = region
        hasStarted = region == nil
    }

    /// Take the next frame, with the runner at `box`. Returns the frames now known to come out,
    /// this one or held ones included, in frame order; often none before the start.
    mutating func admit(_ frame: Frame, box: BBox) -> [Frame] {
        guard !hasEnded else { return [] }
        guard let region else { return [frame] }
        guard let projection = region.projection(box), let span = region.pixelSpan else { return [] }

        if hasStarted {
            hasEnded = projection >= span
            return [frame]
        }

        if projection < 0 {
            pastStart.removeAll()
            preRoll.append(frame)
            if preRoll.count > Self.preRollLimit { preRoll.removeFirst() }
            return []
        }

        if let previous = pastStart.last?.projection, projection <= previous {
            pastStart.removeAll()
        }
        pastStart.append((projection, frame))
        guard pastStart.count >= Self.framesToConfirmStart else { return [] }

        hasStarted = true
        hasEnded = projection >= span
        defer {
            preRoll.removeAll()
            pastStart.removeAll()
        }
        return preRoll + pastStart.map(\.frame)
    }
}
