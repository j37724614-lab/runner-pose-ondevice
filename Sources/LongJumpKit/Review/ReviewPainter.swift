import Foundation

/// Draws a `ReviewDrawing` over the pictures of its video, as the server's OpenCV and PIL would.
///
/// In plain Swift rather than Core Graphics: the shapes are few and small, and this way the pictures can
/// be compared with the server's on Linux.
public struct ReviewPainter: Sendable {
    public let drawing: ReviewDrawing

    public init(_ drawing: ReviewDrawing) {
        self.drawing = drawing
    }

    /// Draws picture number `frame` of the review video over `pixels`: blue, green, red and an unused
    /// byte each, rows `bytesPerRow` apart, as large as the drawing.
    public func paint(_ frame: Int, over pixels: UnsafeMutableRawPointer, bytesPerRow: Int) {
        let canvas = Canvas(
            pixels: pixels.assumingMemoryBound(to: UInt8.self), bytesPerRow: bytesPerRow,
            width: drawing.width, height: drawing.height
        )
        for shape in drawing.shapes[frame] {
            switch shape {
            case let .line(start, end, width, color, smooth):
                canvas.line(from: start, to: end, width: width, color, smooth: smooth)
            case let .circle(center, radius, width, color, smooth):
                canvas.circle(center, radius: radius, width: width, color, smooth: smooth)
            case let .patch(number, corner):
                canvas.patch(drawing.patches[number], at: corner)
            }
        }
    }
}

private struct Canvas {
    var pixels: UnsafeMutablePointer<UInt8>
    var bytesPerRow: Int
    var width: Int
    var height: Int

    func line(
        from start: ReviewDrawing.Point, to end: ReviewDrawing.Point, width: Int,
        _ color: ReviewDrawing.Color, smooth: Bool
    ) {
        let half = Self.halfWidth(width)
        let reach = Int(half.rounded(.up)) + 1
        let (dx, dy) = (Double(end.x - start.x), Double(end.y - start.y))
        let squaredLength = dx * dx + dy * dy
        fill(
            columns: (min(start.x, end.x) - reach)...(max(start.x, end.x) + reach),
            rows: (min(start.y, end.y) - reach)...(max(start.y, end.y) + reach),
            color, smooth: smooth
        ) { x, y in
            let (px, py) = (Double(x - start.x), Double(y - start.y))
            let along = squaredLength == 0 ? 0 : min(1, max(0, (px * dx + py * dy) / squaredLength))
            let (ox, oy) = (px - along * dx, py - along * dy)
            return half - (ox * ox + oy * oy).squareRoot()
        }
    }

    func circle(
        _ center: ReviewDrawing.Point, radius: Int, width: Int?,
        _ color: ReviewDrawing.Color, smooth: Bool
    ) {
        let half = width.map(Self.halfWidth) ?? 0
        let reach = radius + Int(half.rounded(.up)) + 1
        fill(
            columns: (center.x - reach)...(center.x + reach), rows: (center.y - reach)...(center.y + reach),
            color, smooth: smooth
        ) { x, y in
            let (px, py) = (Double(x - center.x), Double(y - center.y))
            let distance = (px * px + py * py).squareRoot()
            guard width != nil else {
                return Double(radius) + (smooth ? Self.filledSmoothMargin : Self.filledMargin) - distance
            }
            return half - abs(distance - Double(radius))
        }
    }

    func patch(_ patch: ReviewDrawing.Patch, at corner: ReviewDrawing.Point) {
        let columns = max(0, -corner.x)..<max(0, min(patch.width, width - corner.x))
        let rows = max(0, -corner.y)..<max(0, min(patch.height, height - corner.y))
        guard columns.lowerBound < columns.upperBound else { return }
        patch.rgba.withUnsafeBytes { source in
            for row in rows {
                var from = 4 * (row * patch.width + columns.lowerBound)
                var to = (corner.y + row) * bytesPerRow + 4 * (corner.x + columns.lowerBound)
                for _ in columns {
                    let opacity = Int(source[from + 3])
                    if opacity > 0 {
                        blend(to, Int(source[from + 2]), opacity)
                        blend(to + 1, Int(source[from + 1]), opacity)
                        blend(to + 2, Int(source[from]), opacity)
                    }
                    from += 4
                    to += 4
                }
            }
        }
    }

    // How wide OpenCV 4.13 really draws, measured on random lines and circles: a line of width 2 covers
    // three pixels, and smooth edges reach a little further out.
    private static let filledMargin = 0.05
    private static let filledSmoothMargin = 0.35
    private static let smoothLineMargin = 0.15

    private static func halfWidth(_ width: Int) -> Double {
        width <= 1 ? 0.5 : Double((width + 1) / 2) + 0.5
    }

    /// Colors the pixels that `inside` (how far within the shape's edge a pixel's middle is) says belong
    /// to the shape; at a smooth edge as far as they do.
    private func fill(
        columns: ClosedRange<Int>, rows: ClosedRange<Int>, _ color: ReviewDrawing.Color, smooth: Bool,
        inside: (Int, Int) -> Double
    ) {
        let columns = columns.clamped(to: 0...(width - 1)), rows = rows.clamped(to: 0...(height - 1))
        for y in rows {
            for x in columns {
                let depth = inside(x, y)
                let covered = smooth ? min(1, depth + 0.5 + Self.smoothLineMargin) : (depth >= 0 ? 1 : 0)
                guard covered > 0 else { continue }
                let opacity = Int((covered * 255).rounded())
                let place = y * bytesPerRow + 4 * x
                blend(place, Int(color.blue), opacity)
                blend(place + 1, Int(color.green), opacity)
                blend(place + 2, Int(color.red), opacity)
            }
        }
    }

    private func blend(_ place: Int, _ value: Int, _ opacity: Int) {
        pixels[place] = UInt8((value * opacity + Int(pixels[place]) * (255 - opacity) + 127) / 255)
    }
}
