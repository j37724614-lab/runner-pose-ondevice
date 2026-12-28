/// `cv2.warpAffine(..., flags=cv2.INTER_LINEAR)` without rotation, on 8-bit BGRA, bit for bit.
///
/// Server crops the runner with that call, so the pose model sees the same pixels here. vImage's
/// affine warp cannot do it: it resamples with Lanczos and samples half a crop pixel away.
///
/// OpenCV works in whole numbers: a position is rounded to 1/32 pixel, so the four weights add up
/// to 1024 and only the final sum is rounded. Outside the source is black.
enum BilinearWarp {
    /// - Parameters: crop = `scale` * source + `offset` for each axis, in OpenCV coordinates
    ///   (pixel centres on whole numbers, origin top left).
    static func warpBGRA(
        source: UnsafePointer<UInt8>, sourceWidth: Int, sourceHeight: Int, sourceRowBytes: Int,
        crop: UnsafeMutablePointer<UInt8>, cropWidth: Int, cropHeight: Int, cropRowBytes: Int,
        scale: (x: Double, y: Double), offset: (x: Double, y: Double)
    ) {
        let columns = samples(count: cropWidth, scale: scale.x, offset: offset.x)
        let rows = samples(count: cropHeight, scale: scale.y, offset: offset.y)

        // A source row resampled to the crop's width, weights included. Neighbouring crop rows
        // mostly need the same two, so the last two are kept.
        var upper = [Int32](repeating: 0, count: cropWidth * 4)
        var lower = upper
        func resample(row: Int, into line: inout [Int32]) {
            guard (0..<sourceHeight).contains(row) else {
                for i in line.indices { line[i] = 0 }
                return
            }
            let pixels = source + row * sourceRowBytes
            line.withUnsafeMutableBufferPointer { line in
                for (x, column) in columns.enumerated() {
                    let hasLeft = column.index >= 0 && column.index < sourceWidth
                    let hasRight = column.index >= -1 && column.index < sourceWidth - 1
                    for channel in 0..<3 {
                        let left = hasLeft ? Int32(pixels[column.index * 4 + channel]) : 0
                        let right = hasRight ? Int32(pixels[(column.index + 1) * 4 + channel]) : 0
                        line[x * 4 + channel] = left * (32 - column.fraction) + right * column.fraction
                    }
                }
            }
        }

        var resampledRow: Int?
        for (y, row) in rows.enumerated() {
            if resampledRow != row.index {
                if resampledRow == row.index - 1 {
                    swap(&upper, &lower)
                } else {
                    resample(row: row.index, into: &upper)
                }
                resample(row: row.index + 1, into: &lower)
                resampledRow = row.index
            }
            let out = crop + y * cropRowBytes
            upper.withUnsafeBufferPointer { upper in
                lower.withUnsafeBufferPointer { lower in
                    for i in 0..<cropWidth * 4 {
                        let sum = upper[i] * (32 - row.fraction) + lower[i] * row.fraction
                        out[i] = UInt8(truncatingIfNeeded: (sum + 512) >> 10)
                    }
                }
            }
            for x in 0..<cropWidth { out[x * 4 + 3] = 255 }
        }
    }

    /// Where each crop pixel falls in the source: the pixel before it, and how many 1/32 pixels on.
    private static func samples(count: Int, scale: Double, offset: Double) -> [(index: Int, fraction: Int32)] {
        let step = 1 / scale
        let start = Int((-offset * step * 1024).rounded(.toNearestOrEven)) + 16
        return (0..<count).map { i in
            let position = (start + Int((step * Double(i) * 1024).rounded(.toNearestOrEven))) >> 5
            return (position >> 5, Int32(position & 31))
        }
    }
}
