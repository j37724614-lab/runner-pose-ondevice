import CoreGraphics
import CoreVideo
import Foundation
import simd

/// S3 — turn a full frame and bbox into an IOSurface-backed BGRA crop sized for
/// the selected pose model. Core ML handles image channel order and normalization.
///
/// Geometry: `Geometry.boxToCenterScale` + `Geometry.affineTransform(...inverse:false)`,
/// then `BilinearWarp` (== `cv2.warpAffine(..., INTER_LINEAR)`, as Server crops).
struct CropWarp {
    let width: Int
    let height: Int
    let padding: Double

    /// Pool of model-sized BGRA buffers, reused frame-to-frame (規劃書 §04 影格路徑).
    private let pool: CVPixelBufferPool

    /// Kept per-frame so S5 can run the inverse transform.
    struct WarpInfo {
        var center: SIMD2<Double>
        var scale: SIMD2<Double>
        var forward: Geometry.Affine
    }

    init(spec: PoseModelSpec, config: Config) throws {
        width = spec.input.width
        height = spec.input.height
        padding = spec.output.kind == .simcc ? spec.input.bboxPadding ?? 1.25 : config.poseCropSafetyScale
        var pool: CVPixelBufferPool?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            kCVPixelBufferMetalCompatibilityKey as String: true,
        ]
        let status = CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey as String: 4] as CFDictionary,
                                             attrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess, let pool else {
            throw RunnerPoseError.cropWarpSetup(status)
        }
        self.pool = pool
    }

    /// - Parameters:
    ///   - frame: source frame, BGRA, IOSurface-backed.
    ///   - box: qualifying runner box in source pixels.
    ///   - frameSize: source frame width/height.
    /// - Returns: a pooled model-sized BGRA crop and its transform.
    func makeCrop(
        from frame: CVPixelBuffer,
        box: BBox,
        frameSize: CGSize
    ) throws -> (crop: CVPixelBuffer, info: WarpInfo) {
        let (center, scale) = Geometry.boxToCenterScale(
            box: box,
            inputWidth: width,
            inputHeight: height,
            safetyScale: padding
        )
        let forward = Geometry.affineTransform(
            center: center,
            scale: scale,
            outputSize: SIMD2(Double(width), Double(height)),
            inverse: false
        )

        var out: CVPixelBuffer?
        let s = CVPixelBufferPoolCreatePixelBuffer(nil, pool, &out)
        guard s == kCVReturnSuccess, let out else { throw RunnerPoseError.cropWarpSetup(s) }

        Self.warpBGRA(src: frame, dst: out, forward: forward)
        return (out, WarpInfo(center: center, scale: scale, forward: forward))
    }

    /// `forward` never rotates (`Geometry.affineTransform`), so each axis has its own scale and offset.
    private static func warpBGRA(src: CVPixelBuffer, dst: CVPixelBuffer, forward: Geometry.Affine) {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            CVPixelBufferUnlockBaseAddress(dst, [])
        }
        BilinearWarp.warpBGRA(
            source: CVPixelBufferGetBaseAddress(src)!.assumingMemoryBound(to: UInt8.self),
            sourceWidth: CVPixelBufferGetWidth(src),
            sourceHeight: CVPixelBufferGetHeight(src),
            sourceRowBytes: CVPixelBufferGetBytesPerRow(src),
            crop: CVPixelBufferGetBaseAddress(dst)!.assumingMemoryBound(to: UInt8.self),
            cropWidth: CVPixelBufferGetWidth(dst),
            cropHeight: CVPixelBufferGetHeight(dst),
            cropRowBytes: CVPixelBufferGetBytesPerRow(dst),
            scale: (forward.a, forward.d),
            offset: (forward.tx, forward.ty)
        )
    }
}
