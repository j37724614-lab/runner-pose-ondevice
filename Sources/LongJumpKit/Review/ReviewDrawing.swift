import Foundation

/// What to draw on every picture of one camera's review video, as the server worked it out
/// (runner-analysis-pipeline core/review_drawing.py): lines, circles and ready-made patches (panels
/// and all text), in drawing order. Which things a review video shows, where and when, is decided
/// there only.
public struct ReviewDrawing: Sendable {
    public enum Failure: Error, Equatable {
        case unknownFormat(Int)
        /// The shapes of this frame do not add up.
        case damaged(frame: Int)
    }

    struct Patch: Decodable, Sendable {
        var width: Int
        var height: Int
        /// Red, green, blue, opacity of each pixel, row by row.
        var rgba: Data
    }

    enum Shape: Equatable, Sendable {
        case line(from: Point, to: Point, width: Int, color: Color, smooth: Bool)
        /// `width` nil: filled.
        case circle(center: Point, radius: Int, width: Int?, color: Color, smooth: Bool)
        /// `at` is its upper left corner.
        case patch(Int, at: Point)
    }

    struct Point: Equatable, Sendable {
        var x: Int
        var y: Int
    }

    struct Color: Equatable, Sendable {
        var red: UInt8
        var green: UInt8
        var blue: UInt8

        init(_ rgb: Int) {
            red = UInt8(truncatingIfNeeded: rgb >> 16)
            green = UInt8(truncatingIfNeeded: rgb >> 8)
            blue = UInt8(truncatingIfNeeded: rgb)
        }
    }

    public let width: Int
    public let height: Int
    public let framesPerSecond: Double
    /// The video's pictures: the number in the camera's own video of each one shown, ascending.
    public let sourceFrames: [Int]
    let patches: [Patch]
    let shapes: [[Shape]]

    public init(json: Data) throws {
        let file = try JSONDecoder().decode(File.self, from: json)
        guard file.format == File.known else { throw Failure.unknownFormat(file.format) }
        width = file.width
        height = file.height
        framesPerSecond = file.fps
        patches = file.patches
        sourceFrames = file.frames.map(\.source)
        shapes = try file.frames.enumerated().map { index, frame in
            guard let shapes = Self.shapes(frame.shapes, patches: file.patches) else {
                throw Failure.damaged(frame: index)
            }
            return shapes
        }
    }

    private struct File: Decodable {
        static let known = 1

        struct Frame: Decodable {
            var source: Int
            /// One shape after the other; its first number says how many follow.
            var shapes: [Int]
        }

        var format: Int
        var width: Int
        var height: Int
        var fps: Double
        var patches: [Patch]
        var frames: [Frame]
    }

    /// The first number of a shape (core/canvas.py LINE, CIRCLE, PATCH).
    private enum Kind: Int {
        case line = 0, circle, patch
    }

    private static func shapes(_ numbers: [Int], patches: [Patch]) -> [Shape]? {
        var shapes: [Shape] = []
        var rest = numbers[...]
        func take(_ count: Int) -> [Int]? {
            guard rest.count >= count else { return nil }
            defer { rest = rest.dropFirst(count) }
            return Array(rest.prefix(count))
        }
        while let number = rest.popFirst() {
            switch Kind(rawValue: number) {
            case .line:
                guard let n = take(7) else { return nil }
                shapes.append(.line(
                    from: Point(x: n[0], y: n[1]), to: Point(x: n[2], y: n[3]),
                    width: n[4], color: Color(n[5]), smooth: n[6] == 1
                ))
            case .circle:
                guard let n = take(6) else { return nil }
                shapes.append(.circle(
                    center: Point(x: n[0], y: n[1]), radius: n[2],
                    width: n[3] < 0 ? nil : n[3], color: Color(n[4]), smooth: n[5] == 1
                ))
            case .patch:
                guard let n = take(3), patches.indices.contains(n[0]),
                      patches[n[0]].rgba.count == 4 * patches[n[0]].width * patches[n[0]].height
                else { return nil }
                shapes.append(.patch(n[0], at: Point(x: n[1], y: n[2])))
            case nil:
                return nil
            }
        }
        return shapes
    }
}
