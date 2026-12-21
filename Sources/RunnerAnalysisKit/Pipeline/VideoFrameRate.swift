import AVFoundation
import Foundation

/// A video's frame rate as Server reads it. Server takes `cv2.CAP_PROP_FPS`, which is FFmpeg's
/// average frame rate: the number of video samples over the sum of their durations (the
/// sample table). AVFoundation's `nominalFrameRate` divides by the track duration in the file
/// header instead. Session fc3e06f7's file has 173 samples of 1/24 s but a header 50 ms longer,
/// so the iPad read 23.83 fps where Server read 24.
public struct VideoFrameRate: Sendable, Equatable {
    public var fps: Double
    /// Video samples in the file: the frames Server's reader yields.
    public var frameCount: Int

    public init(fps: Double, frameCount: Int) {
        self.fps = fps
        self.frameCount = frameCount
    }

    /// Reads the sample timing without decoding. nil when the file has no video track or its
    /// samples carry no durations; throws when the file cannot be read.
    public static func measure(_ url: URL) async throws -> VideoFrameRate? {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { return nil }
        let reader = try AVAssetReader(asset: asset)
        // nil settings: the compressed samples as stored, so nothing is decoded.
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
        defer { reader.cancelReading() }

        var frameCount = 0
        var duration = CMTime.zero
        while let buffer = output.copyNextSampleBuffer() {
            let samples = CMSampleBufferGetNumSamples(buffer)
            guard samples > 0 else { continue }
            let bufferDuration = CMSampleBufferGetDuration(buffer)
            guard bufferDuration.isValid, bufferDuration.isNumeric else { return nil }
            frameCount += samples
            duration = CMTimeAdd(duration, bufferDuration)
        }
        if reader.status == .failed {
            throw reader.error ?? CocoaError(.fileReadUnknown)
        }
        return VideoFrameRate(sampleCount: frameCount, totalDuration: duration.seconds)
    }

    /// nil unless both are positive.
    init?(sampleCount: Int, totalDuration seconds: Double) {
        guard sampleCount > 0, seconds.isFinite, seconds > 0 else { return nil }
        self.init(fps: Double(sampleCount) / seconds, frameCount: sampleCount)
    }
}
