import AVFoundation
import Foundation

/// A video that is still being filmed: the parts of about one second that the camera writes next to its
/// normal recording (the App's RecordingPartsWriter: `00000.part` the header, `00001.part`..., then
/// `finished` with their number, or `failed` with the reason), joined in one file that grows with them.
///
/// Joined, because a part cannot be read by itself: an iPhone's HEVC parts begin with three frames that
/// need the part before them.
///
/// One caller at a time, except `recordingIsOver()`.
public final class LiveVideo: @unchecked Sendable {
    public enum Failure: Error, Equatable {
        /// The camera could not write the parts, for this reason.
        case notRecorded(String)
        /// The recording is over, but its last part does not come.
        case incomplete
    }

    /// The parts so far. Not to be read while `grow()` runs.
    let url: URL
    public private(set) var partCount = 0
    /// When `grow()` saw that the recording was finished.
    public private(set) var finishedAt: Date?

    private let folder: URL
    private let isHot: @Sendable () -> Bool
    private let lastPartPatience: TimeInterval
    private static let checkInterval: UInt64 = 50_000_000 // ns
    /// `frameSize()` read the first part, which `grow()` has not told its caller about.
    private var isAhead = false
    private let lock = NSLock()
    private var overSince: Date?

    public convenience init(partsIn folder: URL) {
        self.init(partsIn: folder, isHot: {
            ProcessInfo.processInfo.thermalState.rawValue >= ProcessInfo.ThermalState.serious.rawValue
        })
    }

    init(partsIn folder: URL, lastPartPatience: TimeInterval = 2, isHot: @escaping @Sendable () -> Bool) {
        self.folder = folder
        self.lastPartPatience = lastPartPatience
        self.isHot = isHot
        url = folder.appendingPathComponent("video.mp4")
    }

    /// The recording has stopped: from now on a part that does not come is not waited for long.
    public func recordingIsOver() {
        lock.lock()
        defer { lock.unlock() }
        overSince = overSince ?? Date()
    }

    /// Size in pixels of the frames. Waits for the first of them.
    public func frameSize() async throws -> CGSize {
        if !isAhead { isAhead = try await grow() }
        return try await VideoFrameReader.info(for: url).frameSize
    }

    /// Waits for new frames and adds them to the file; false when the recording is over and they are
    /// all in it. A phone that is hot is left alone while it films: the frames wait until it stops.
    func grow() async throws -> Bool {
        if isAhead {
            isAhead = false
            return true
        }
        while true {
            try Task.checkCancellation()
            // before the parts are looked for: what is there then is all there is
            let total = try finishedPartCount()
            if total != nil || !isHot() {
                let before = partCount
                while try appendNextPart() {}
                // the header alone has no frames
                if partCount > max(before, 1) { return true }
            }
            if let total {
                guard partCount == total else { throw Failure.incomplete }
                return false
            }
            if let overSince = lock.withLock({ overSince }), Date().timeIntervalSince(overSince) > lastPartPatience {
                throw Failure.incomplete
            }
            try await Task.sleep(nanoseconds: Self.checkInterval)
        }
    }

    /// Removes the file and what is left of the parts.
    public func remove() {
        try? FileManager.default.removeItem(at: folder)
    }

    private func finishedPartCount() throws -> Int? {
        if let reason = try? String(contentsOf: folder.appendingPathComponent("failed"), encoding: .utf8) {
            throw Failure.notRecorded(reason)
        }
        guard let text = try? String(contentsOf: folder.appendingPathComponent("finished"), encoding: .utf8),
              let count = Int(text) else { return nil }
        finishedAt = finishedAt ?? Date()
        return count
    }

    private func appendNextPart() throws -> Bool {
        let part = folder.appendingPathComponent(String(format: "%05d.part", partCount))
        guard FileManager.default.fileExists(atPath: part.path) else { return false }
        let data = try Data(contentsOf: part)
        if partCount == 0 {
            try data.write(to: url)
        } else {
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.seekToEnd()
            try file.write(contentsOf: data)
        }
        partCount += 1
        try? FileManager.default.removeItem(at: part) // a long take would fill the phone twice
        return true
    }
}

/// The prescan of a video that is still being filmed. In the end the same as `PrescanFilter.scan` of the
/// finished video; on the way it gives the frames of its ranges as soon as they are certain, which is at
/// most `Config.prescanBufferSec` after they were filmed.
struct LivePrescan {
    /// Of all frames so far.
    private(set) var result = PrescanFilter.Result(ranges: [], sampledCount: 0, hitCount: 0, totalFrames: 0, elapsed: 0)

    private let filter: PrescanFilter
    private let fps: Double
    private var hitFrames: [Int] = []
    /// The frames before this one are certain, and were given out if they are in a range.
    private var certain = 0

    init(filter: PrescanFilter, fps: Double) {
        self.filter = filter
        self.fps = fps
    }

    /// Looks at the frames that `url` has more than the last time; the ranges that became certain.
    mutating func look(at url: URL) async throws -> [PrescanFilter.FrameRange] {
        let started = Date()
        var number = result.totalFrames
        var times = result.frameTimes
        var hits: [Int] = []
        var projections: [(frame: Int, projection: Double)] = []
        var sampled = 0
        try await VideoFrameReader.forEachFrame(url: url, after: times.last) { time, pixelBuffer in
            defer { number += 1 }
            times.append(time)
            guard number % filter.config.prescanStride == 0 else { return }
            sampled += 1
            let seen = try await filter.look(at: pixelBuffer)
            if seen.isHit { hits.append(number) }
            if let projection = seen.projection { projections.append((number, projection)) }
        }
        result.frameTimes = times
        result.sampledCount += sampled
        result.runnerProjections += projections
        result.elapsed += Date().timeIntervalSince(started)
        return settle(hits: hits, totalFrames: number)
    }

    /// `hits` among the frames that make `totalFrames` of them; the ranges that became certain.
    mutating func settle(hits: [Int], totalFrames: Int) -> [PrescanFilter.FrameRange] {
        hitFrames += hits
        result.hitCount = hitFrames.count
        result.totalFrames = totalFrames
        result.ranges = filter.ranges(around: hitFrames, totalFrames: totalFrames, fps: fps)

        let new = result.ranges.filter { $0.endFrame >= certain }.map { range in
            PrescanFilter.FrameRange(startFrame: max(range.startFrame, certain), endFrame: range.endFrame)
        }
        // A person on the next frame would add the frames of the buffer before it, no earlier ones.
        certain = max(certain, totalFrames - filter.bufferFrames(fps: fps), (result.ranges.last?.endFrame ?? -1) + 1)
        return new
    }
}
