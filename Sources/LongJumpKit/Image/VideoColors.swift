/// Which weights a video's colours were stored with.
public enum VideoColorMatrix: Sendable {
    /// ITU-R BT.601 (SMPTE 170M); also of a video that does not say.
    case bt601
    case bt709
}

extension PixelImage {
    /// A decoded video frame in blue, green and red, exactly as the server's OpenCV gives it: libswscale's
    /// 16-bit arithmetic, and one colour for each square of 2 x 2 pixels.  The rules look for the board by
    /// its colour, and the system's own conversion is up to 24 levels away.
    ///
    /// - Parameters:
    ///   - luma: 8-bit video-range Y, `height` rows of `lumaBytesPerRow`.
    ///   - chroma: Cb and Cr in turn, one pair for 2 x 2 pixels, rows of `chromaBytesPerRow`.
    public init(
        width: Int, height: Int,
        luma: UnsafePointer<UInt8>, lumaBytesPerRow: Int,
        chroma: UnsafePointer<UInt8>, chromaBytesPerRow: Int,
        matrix: VideoColorMatrix
    ) {
        // libswscale's ff_yuv2rgb_coeffs (16.16), scaled to its 3.13 factors
        let yFactor: Int32 = 9539
        let (redFromCr, blueFromCb, greenFromCb, greenFromCr): (Int32, Int32, Int32, Int32) = switch matrix {
        case .bt601: (13075, 16525, -3209, -6660)
        case .bt709: (14686, 17305, -1747, -4366)
        }
        func level(_ value: Int32) -> UInt8 { UInt8(Swift.min(Swift.max(value, 0), 255)) }
        let data = [UInt8](unsafeUninitializedCapacity: width * height * 3) { out, count in
            for y in 0..<height {
                let row = luma + y * lumaBytesPerRow
                let colors = chroma + (y / 2) * chromaBytesPerRow
                for x in 0..<width {
                    let light = ((Int32(row[x]) - 16) * 8 * yFactor) >> 16
                    let cb = (Int32(colors[x & ~1]) - 128) * 8
                    let cr = (Int32(colors[x | 1]) - 128) * 8
                    let pixel = (y * width + x) * 3
                    out[pixel] = level(light + (cb * blueFromCb) >> 16)
                    out[pixel + 1] = level(light + (cb * greenFromCb) >> 16 + (cr * greenFromCr) >> 16)
                    out[pixel + 2] = level(light + (cr * redFromCr) >> 16)
                }
            }
            count = width * height * 3
        }
        self.init(width: width, height: height, layout: .bgr, data: data)
    }
}
