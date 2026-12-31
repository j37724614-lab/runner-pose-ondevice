import AVFoundation
import CoreMedia
import CoreVideo

/// S1 — zero-copy frame decode, restricted to the prescan valid ranges.
///
/// `AVAssetReaderTrackOutput` with `alwaysCopiesSampleData = false`, BGRA, IOSurface
/// backed (規劃書 §04 影格路徑). Not `AVPlayer`.
struct DecodedFrame {
    var pixelBuffer: CVPixelBuffer
    var frameIndex: Int
    var timestamp: CMTime
    var frameSize: CGSize
}

struct VideoInfo: Sendable {
    var frameSize: CGSize
    var nominalFPS: Double
    var totalFrames: Int
}

enum VideoFrameReader {

    static func info(for url: URL) async throws -> VideoInfo {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RunnerPoseError.noVideoTrack(url)
        }
        let size = try await track.load(.naturalSize)
        let fps = Double(try await track.load(.nominalFrameRate))
        let dur = try await asset.load(.duration)
        return VideoInfo(
            frameSize: size,
            nominalFPS: fps,
            totalFrames: max(0, Int((dur.seconds * fps).rounded()))
        )
    }

    /// Yields frames whose index falls inside one of `ranges`. `ranges` empty -> whole video.
    static func frames(
        url: URL,
        in ranges: [PrescanFilter.FrameRange]
    ) -> AsyncThrowingStream<DecodedFrame, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let asset = AVURLAsset(url: url)
                    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                        throw RunnerPoseError.noVideoTrack(url)
                    }
                    let reader = try AVAssetReader(asset: asset)
                    let output = AVAssetReaderTrackOutput(
                        track: track,
                        outputSettings: [
                            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
                        ]
                    )
                    output.alwaysCopiesSampleData = false
                    reader.add(output)

                    // Reading the whole track and index-filtering keeps the port close to
                    // the Python loop. Per-range seeking (reader.timeRange) is a P2
                    // refinement when kept_ratio is low. TODO(mac): benchmark both.
                    reader.startReading()

                    let wanted = Self.frameSet(ranges)
                    var idx = 0
                    while reader.status == .reading, let sample = output.copyNextSampleBuffer() {
                        defer { idx += 1 }
                        if let wanted, !wanted.contains(idx) { continue }
                        guard let px = CMSampleBufferGetImageBuffer(sample) else { continue }
                        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
                        let frameSize = CGSize(
                            width: CVPixelBufferGetWidth(px),
                            height: CVPixelBufferGetHeight(px)
                        )
                        continuation.yield(DecodedFrame(
                            pixelBuffer: px,
                            frameIndex: idx,
                            timestamp: pts,
                            frameSize: frameSize
                        ))
                        try Task.checkCancellation()
                    }
                    if reader.status == .failed { throw reader.error ?? RunnerPoseError.videoUnreadable(url) }
                    reader.cancelReading()
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Reads and processes frames sequentially in the caller's task.
    ///
    /// This gives the pipeline strict back-pressure: the next sample is not pulled
    /// until downstream processing has finished with the current `DecodedFrame`.
    ///
    /// Only `ranges` are decoded (each from the key frame before it); empty -> the whole video.
    /// `times` are the prescan's and number the frames. Throws when a frame of a range is missing.
    static func forEachFrame(
        url: URL,
        in ranges: [PrescanFilter.FrameRange],
        times: FrameTimes,
        _ body: (DecodedFrame) async throws -> Void
    ) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RunnerPoseError.noVideoTrack(url)
        }
        let wanted = ranges.isEmpty ? [0..<times.count] : ranges.map {
            // a range may end past the last frame: the prescan counts frames from the duration
            $0.startFrame..<max($0.startFrame, min($0.endFrame + 1, times.count))
        }
        for frames in wanted where !frames.isEmpty {
            try await read(
                times.span(of: ClosedRange(frames)), of: track, in: asset, url: url, count: frames.count,
                number: { time in times.number(of: time).flatMap { frames.contains($0) ? $0 : nil } }, body
            )
        }
    }

    /// Decodes the frames shown after `time`, or with nil all of them.
    static func forEachFrame(
        url: URL,
        after time: CMTime?,
        _ body: (CMTime, CVPixelBuffer) async throws -> Void
    ) async throws {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RunnerPoseError.noVideoTrack(url)
        }
        try await read(
            CMTimeRange(start: time ?? .zero, end: .positiveInfinity), of: track, in: asset, url: url, count: nil,
            number: { shown in time.map { shown > $0 } ?? true ? 0 : nil }
        ) { frame in
            try await body(frame.timestamp, frame.pixelBuffer)
        }
    }

    /// When each frame of the video is shown, in order, without decoding it.
    static func times(of url: URL) async throws -> [CMTime] {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RunnerPoseError.noVideoTrack(url)
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil) // the samples as stored
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RunnerPoseError.videoUnreadable(url) }
        defer { reader.cancelReading() }

        var times: [CMTime] = []
        while let buffer = output.copyNextSampleBuffer() {
            for sample in 0..<CMSampleBufferGetNumSamples(buffer) {
                var timing = CMSampleTimingInfo()
                guard CMSampleBufferGetSampleTimingInfo(buffer, at: sample, timingInfoOut: &timing) == noErr else {
                    throw RunnerPoseError.videoUnreadable(url)
                }
                times.append(timing.presentationTimeStamp)
            }
        }
        if reader.status == .failed { throw reader.error ?? RunnerPoseError.videoUnreadable(url) }
        return times.sorted() // stored in the order they are decoded in
    }

    /// Decodes the frames shown at exactly `times` (seconds, ascending, as a reader gave them before) and
    /// gives `body` each with its place in `times`. Throws when one of them is missing.
    static func forEachFrame(
        url: URL,
        shownAt times: [Double],
        _ body: (Int, CVPixelBuffer) async throws -> Void
    ) async throws {
        guard let first = times.first, let last = times.last else { return }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RunnerPoseError.noVideoTrack(url)
        }
        let places = Dictionary(times.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        // a hundredth of a second to spare on both sides, for the rounding of the times
        let span = CMTimeRange(
            start: CMTime(seconds: max(0, first - 0.01), preferredTimescale: 90_000),
            end: CMTime(seconds: last + 0.01, preferredTimescale: 90_000)
        )
        try await read(
            span, of: track, in: asset, url: url, count: times.count, number: { places[$0.seconds] }
        ) { frame in
            try await body(frame.frameIndex, frame.pixelBuffer)
        }
    }

    /// Decodes what is shown in `span` and gives `body` the frames that have a `number`: `count` of them,
    /// when that is known.
    private static func read(
        _ span: CMTimeRange,
        of track: AVAssetTrack,
        in asset: AVAsset,
        url: URL,
        count: Int?,
        number: (CMTime) -> Int?,
        _ body: (DecodedFrame) async throws -> Void
    ) async throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
        )
        output.alwaysCopiesSampleData = false
        reader.add(output)
        reader.timeRange = span

        guard reader.startReading() else {
            throw reader.error ?? RunnerPoseError.videoUnreadable(url)
        }
        defer { reader.cancelReading() }

        var framesRead = 0
        while reader.status == .reading, let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            guard let number = number(pts) else { continue }
            framesRead += 1
            guard let px = CMSampleBufferGetImageBuffer(sample) else { continue }
            let frameSize = CGSize(
                width: CVPixelBufferGetWidth(px),
                height: CVPixelBufferGetHeight(px)
            )
            try await body(DecodedFrame(
                pixelBuffer: px,
                frameIndex: number,
                timestamp: pts,
                frameSize: frameSize
            ))
        }
        if reader.status == .failed {
            throw reader.error ?? RunnerPoseError.videoUnreadable(url)
        }
        if let count, framesRead != count {
            DebugLog.mark("Reader: \(framesRead) of the \(count) frames from \(span.start.seconds) s on")
            throw RunnerPoseError.videoUnreadable(url)
        }
    }

    private static func frameSet(_ ranges: [PrescanFilter.FrameRange]) -> Set<Int>? {
        guard !ranges.isEmpty else { return nil }
        var s = Set<Int>()
        for r in ranges { for f in r.startFrame...r.endFrame { s.insert(f) } }
        return s
    }
}
