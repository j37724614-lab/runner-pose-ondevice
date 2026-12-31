import AVFoundation
import CoreImage
import Foundation
import LongJumpKit

/// Makes a camera's review video on the phone that filmed it: its own pictures with the server's
/// `ReviewDrawing` over them. The server checks the video before it uses it, so whatever is not right
/// here ends the work: the server then draws the video itself.
public enum ReviewVideoWriter {
    public enum Failure: LocalizedError {
        /// The drawing is not of this video.
        case differentVideo(String)
        case notReadable
        case notWritten

        public var errorDescription: String? {
            switch self {
            case .differentVideo(let difference): return "The drawing is not of this video: \(difference)"
            case .notReadable: return "The video cannot be read."
            case .notWritten: return "The review video cannot be written."
            }
        }
    }

    private static let bitsPerSecond = 3_000_000 // the server's videos of a jump have 2.4 million

    /// Writes the pictures of the video at `source` that the server's file at `drawing` names, drawn on,
    /// to `destination`.
    public static func write(drawingAt drawing: URL, over source: URL, to destination: URL) async throws {
        try await write(ReviewDrawing(json: Data(contentsOf: drawing)), over: source, to: destination)
    }

    static func write(_ drawing: ReviewDrawing, over source: URL, to destination: URL) async throws {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw Failure.notReadable }
        let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
        guard size == CGSize(width: drawing.width, height: drawing.height), turn.isIdentity else {
            throw Failure.differentVideo("\(size), \(turn)")
        }
        try? FileManager.default.removeItem(at: destination)
        do {
            try await write(ReviewPainter(drawing), over: track, of: asset, to: destination)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    private static func write(
        _ painter: ReviewPainter, over track: AVAssetTrack, of asset: AVAsset, to destination: URL
    ) async throws {
        let reader = try AVAssetReader(asset: asset)
        let pictures = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        pictures.alwaysCopiesSampleData = false
        reader.add(pictures)
        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true // plays while it loads
        let input = videoInput(painter.drawing)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: painter.drawing.width,
            kCVPixelBufferHeightKey as String: painter.drawing.height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ])
        writer.add(input)
        guard reader.startReading() else { throw reader.error ?? Failure.notReadable }
        defer { reader.cancelReading() }
        guard writer.startWriting() else { throw writer.error ?? Failure.notWritten }
        writer.startSession(atSourceTime: .zero)

        let toColors = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])
        let shown = painter.drawing.sourceFrames
        func time(_ written: Int) -> CMTime {
            CMTime(seconds: Double(written) / painter.drawing.framesPerSecond, preferredTimescale: 90_000)
        }
        var written = 0
        var number = 0 // in the camera's video, as the server and the analysis count
        while written < shown.count, let sample = pictures.copyNextSampleBuffer() {
            try Task.checkCancellation()
            defer { number += 1 }
            guard number == shown[written] else { continue }
            guard let picture = CMSampleBufferGetImageBuffer(sample) else { throw Failure.notReadable }
            while !input.isReadyForMoreMediaData, writer.status == .writing {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            let drawn = try autoreleasepool {
                try draw(painter, frame: written, over: picture, with: toColors, into: adaptor)
            }
            guard adaptor.append(drawn, withPresentationTime: time(written)) else {
                throw writer.error ?? Failure.notWritten
            }
            written += 1
        }
        if reader.status == .failed { throw reader.error ?? Failure.notReadable }
        guard written == shown.count else {
            throw Failure.differentVideo("\(number) pictures, but number \(shown[written]) is to be shown")
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: time(written))
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? Failure.notWritten }
    }

    private static func videoInput(_ drawing: ReviewDrawing) -> AVAssetWriterInput {
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: drawing.width,
            AVVideoHeightKey: drawing.height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: bitsPerSecond],
            AVVideoColorPropertiesKey: [
                AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
            ],
        ])
        input.expectsMediaDataInRealTime = false
        return input
    }

    /// A picture of the camera with the drawing of `frame` over it, in the writer's memory.
    private static func draw(
        _ painter: ReviewPainter, frame: Int, over picture: CVPixelBuffer, with toColors: CIContext,
        into adaptor: AVAssetWriterInputPixelBufferAdaptor
    ) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool,
              CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer
        else { throw Failure.notWritten }
        toColors.render(CIImage(cvPixelBuffer: picture), to: buffer)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let pixels = CVPixelBufferGetBaseAddress(buffer) else { throw Failure.notWritten }
        painter.paint(frame, over: pixels, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
        return buffer
    }
}
