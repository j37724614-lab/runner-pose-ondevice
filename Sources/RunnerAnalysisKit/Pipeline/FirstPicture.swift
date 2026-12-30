import AVFoundation
import LongJumpKit
import RunnerPoseKit

/// The first frame of a video in the colours Server's OpenCV gives it, for the rules that look for the
/// take-off board by its colour. The decoder's own values are the same on both; only turning them into
/// red, green and blue differs, so that is not left to the system.
enum FirstPicture {
    static func read(from url: URL) async throws -> PixelImage {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw RunnerPoseError.noVideoTrack(url)
        }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? RunnerPoseError.videoUnreadable(url) }
        defer { reader.cancelReading() }
        guard let sample = output.copyNextSampleBuffer(), let picture = CMSampleBufferGetImageBuffer(sample) else {
            throw reader.error ?? RunnerPoseError.videoUnreadable(url)
        }
        let format = try await track.load(.formatDescriptions).first
        CVPixelBufferLockBaseAddress(picture, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(picture, .readOnly) }
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(picture, 0),
              let chroma = CVPixelBufferGetBaseAddressOfPlane(picture, 1)
        else { throw RunnerPoseError.videoUnreadable(url) }
        return PixelImage(
            width: CVPixelBufferGetWidth(picture),
            height: CVPixelBufferGetHeight(picture),
            luma: luma.assumingMemoryBound(to: UInt8.self),
            lumaBytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(picture, 0),
            chroma: chroma.assumingMemoryBound(to: UInt8.self),
            chromaBytesPerRow: CVPixelBufferGetBytesPerRowOfPlane(picture, 1),
            matrix: matrix(namedBy: format)
        )
    }

    /// What the file says, as OpenCV reads it; the picture's own attachment may be the system's guess.
    private static func matrix(namedBy format: CMFormatDescription?) -> VideoColorMatrix {
        let named = format.flatMap {
            CMFormatDescriptionGetExtension($0, extensionKey: kCMFormatDescriptionExtension_YCbCrMatrix)
        } as? String
        return named == kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2 as String ? .bt709 : .bt601
    }
}
