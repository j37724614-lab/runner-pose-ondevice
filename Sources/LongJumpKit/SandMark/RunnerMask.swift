/// The runner's outline in the part of a video frame that was looked at: `mask` covers the source-frame
/// rectangle starting at (`left`, `top`); nothing outside it is the runner's.
public struct RunnerMask: Sendable, Equatable {
    public var left: Int
    public var top: Int
    public var mask: BinaryMask

    public init(left: Int, top: Int, mask: BinaryMask) {
        self.left = left
        self.top = top
        self.mask = mask
    }

    /// From the area that was looked at (left, top, right, bottom) read row by row: how many pixels are not
    /// the runner's, then how many are, and so on.  nil when the runs do not fill the area.
    public init?(roi: [Int], runs: [Int]) {
        guard roi.count == 4, roi[2] >= roi[0], roi[3] >= roi[1], runs.allSatisfy({ $0 >= 0 }) else { return nil }
        let (width, height) = (roi[2] - roi[0], roi[3] - roi[1])
        guard runs.reduce(0, +) == width * height else { return nil }
        let pixels = runs.enumerated().flatMap { [UInt8](repeating: UInt8($0.offset % 2), count: $0.element) }
        self.init(left: roi[0], top: roi[1], mask: BinaryMask(width: width, height: height, data: pixels))
    }
}

/// The runner's outlines around the landing, found before the rules run (given_outlines.GivenOutlines).
public protocol RunnerMaskSource {
    /// Whether every one of `frames` was looked at.
    func covers(_ frames: ClosedRange<Int>) -> Bool
    /// The runner's outline in `frame`; nil when no runner was found.
    func runnerMask(frame: Int) -> RunnerMask?
}
