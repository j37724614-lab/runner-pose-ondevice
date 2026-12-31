import CoreMedia

/// When each frame of a video is shown, by frame number, as the prescan read them all. A reader that
/// starts in the middle of the video knows from it which frame it is at: the frame rate does not
/// tell, a phone's frames are not evenly spaced.
struct FrameTimes {
    private var times: [CMTime] = []

    var count: Int { times.count }
    var last: CMTime? { times.last }

    mutating func append(_ time: CMTime) { times.append(time) }

    /// The frame shown at exactly `time`.
    func number(of time: CMTime) -> Int? {
        var (low, high) = (0, times.count)
        while low < high {
            let middle = (low + high) / 2
            if times[middle] < time { low = middle + 1 } else { high = middle }
        }
        return low < times.count && times[low] == time ? low : nil
    }

    /// What a reader has to read for `frames`, with a frame to spare on both sides.
    func span(of frames: ClosedRange<Int>) -> CMTimeRange {
        let end = frames.upperBound + 2
        return CMTimeRange(
            start: times[max(0, frames.lowerBound - 1)],
            end: end < times.count ? times[end] : .positiveInfinity
        )
    }
}
