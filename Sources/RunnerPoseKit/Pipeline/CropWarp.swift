import Accelerate
import CoreGraphics
import CoreImage
import CoreVideo
import simd

/// S3 — turn a full frame and bbox into an IOSurface-backed BGRA crop sized for
/// the selected pose model. Core ML handles image channel order and normalization.
///
/// Geometry: `Geometry.boxToCenterScale` + `Geometry.affineTransform(...inverse:false)`,
/// then a bilinear affine warp (== `cv2.warpAffine(..., INTER_LINEAR)` in the pipeline's
/// `PreProcess`).
struct CropWarp {
    let width: Int
    let height: Int
    let padding: Double
    let highQualityResampling: Bool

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
        highQualityResampling = spec.output.kind == .heatmap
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

        try Self.warpBGRA(src: frame, dst: out, forward: forward, highQualityResampling: highQualityResampling)
        return (out, WarpInfo(center: center, scale: scale, forward: forward))
    }

    /// Bilinear affine warp, BGRA8888.
    ///
    /// TODO(mac): verify the transform *direction*. `cv2.warpAffine` takes the src→dst
    /// matrix and samples the inverse; `vImageAffineWarp_ARGB8888` takes a
    /// `vImage_AffineTransform` that also maps src→dst (it inverts internally). So
    /// `forward.cg` should be correct as-is, but confirm on a checkerboard fixture in
    /// `DarkPoseParityTests`. `kvImageBackgroundColorFill` = black, matching cv2's
    /// default 0 border.
    static func warpBGRA(
        src: CVPixelBuffer, dst: CVPixelBuffer, forward: Geometry.Affine, highQualityResampling: Bool = true
    ) throws {
        CVPixelBufferLockBaseAddress(src, .readOnly)
        CVPixelBufferLockBaseAddress(dst, [])
        defer {
            CVPixelBufferUnlockBaseAddress(src, .readOnly)
            CVPixelBufferUnlockBaseAddress(dst, [])
        }

        var srcBuf = vImage_Buffer(
            data: CVPixelBufferGetBaseAddress(src),
            height: vImagePixelCount(CVPixelBufferGetHeight(src)),
            width: vImagePixelCount(CVPixelBufferGetWidth(src)),
            rowBytes: CVPixelBufferGetBytesPerRow(src)
        )
        var dstBuf = vImage_Buffer(
            data: CVPixelBufferGetBaseAddress(dst),
            height: vImagePixelCount(CVPixelBufferGetHeight(dst)),
            width: vImagePixelCount(CVPixelBufferGetWidth(dst)),
            rowBytes: CVPixelBufferGetBytesPerRow(dst)
        )

        let sourceHeight = Double(CVPixelBufferGetHeight(src))
        let destinationHeight = Double(CVPixelBufferGetHeight(dst))
        var xform = forward.vImageTransform(
            sourceHeight: sourceHeight,
            destinationHeight: destinationHeight
        )
        var bg: Pixel_8888 = (0, 0, 0, 255)
        let err = withUnsafePointer(to: &bg) { bgPtr in
            vImageAffineWarp_ARGB8888(
                &srcBuf, &dstBuf, nil, &xform, bgPtr,
                vImage_Flags(kvImageBackgroundColorFill | (highQualityResampling ? kvImageHighQualityResampling : 0))
            )
        }
        guard err == kvImageNoError else { throw RunnerPoseError.warpFailed(err) }
    }
}

private extension Geometry.Affine {
    /// `Geometry.Affine` is in OpenCV/top-left coordinates. vImage affine warps use
    /// bottom-left coordinates, so convert the same source -> destination mapping
    /// before passing it to `vImageAffineWarp_ARGB8888`.
    func vImageTransform(sourceHeight: Double, destinationHeight: Double) -> vImage_AffineTransform {
        let topLeftA = a
        let topLeftB = b
        let topLeftC = c
        let topLeftD = d

        let bottomLeftA = topLeftA
        let bottomLeftB = -topLeftB
        let bottomLeftTX = tx + topLeftB * sourceHeight

        let bottomLeftC = -topLeftC
        let bottomLeftD = topLeftD
        let bottomLeftTY = destinationHeight - topLeftD * sourceHeight - ty

        return vImage_AffineTransform(
            a: Float(bottomLeftA),
            b: Float(bottomLeftC),
            c: Float(bottomLeftB),
            d: Float(bottomLeftD),
            tx: Float(bottomLeftTX),
            ty: Float(bottomLeftTY)
        )
    }
}
