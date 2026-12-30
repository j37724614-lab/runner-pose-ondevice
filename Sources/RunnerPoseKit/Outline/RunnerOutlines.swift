/// Where the runner is in some frames of a video, pixel by pixel. Server's long-jump rules find from
/// these where the athlete touched the sand (runner-analysis-pipeline core/longjump/given_outlines.py).
public struct RunnerOutlines: Codable, Sendable, Equatable {
    public struct Frame: Codable, Sendable, Equatable {
        public var frame: Int
        /// The pixels that were looked at: left, top, right, bottom.
        public var roi: [Int]
        /// Through `roi` row by row: how many pixels are not the runner's, then how many are, then how
        /// many are not, ...; nil when no runner was found.
        public var runs: [Int]?

        public init(frame: Int, roi: [Int], runs: [Int]?) {
            self.frame = frame
            self.roi = roi
            self.runs = runs
        }
    }

    /// The size of the video's frames.
    public var width: Int
    public var height: Int
    public var frames: [Frame]

    public init(width: Int, height: Int, frames: [Frame]) {
        self.width = width
        self.height = height
        self.frames = frames
    }
}
