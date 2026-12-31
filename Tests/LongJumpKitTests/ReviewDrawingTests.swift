import XCTest
@testable import LongJumpKit

/// The review video's drawing against OpenCV 4.13 and PIL (Fixtures/unit/review_drawing.json).
final class ReviewDrawingTests: XCTestCase {
    private var fixture: JSONValue!
    private var drawing: ReviewDrawing!

    override func setUpWithError() throws {
        fixture = try Fixtures.unit("review_drawing")
        drawing = try ReviewDrawing(json: JSONEncoder().encode(fixture["drawing"]!))
    }

    private func pixels(_ value: JSONValue?) throws -> [UInt8] {
        try [UInt8](XCTUnwrap(Data(base64Encoded: XCTUnwrap(value?.stringValue))))
    }

    /// The background with picture `number` drawn over it, as rows of blue, green and red.
    private func painted(_ number: Int, over background: [UInt8]) -> [UInt8] {
        let (width, height, padding) = (drawing.width, drawing.height, 32) // decoders pad their rows
        let bytesPerRow = 4 * width + padding
        var buffer = [UInt8](repeating: 200, count: bytesPerRow * height)
        for pixel in 0..<(width * height) {
            for channel in 0..<3 {
                buffer[pixel / width * bytesPerRow + pixel % width * 4 + channel] = background[3 * pixel + channel]
            }
        }
        buffer.withUnsafeMutableBytes {
            ReviewPainter(drawing).paint(number, over: $0.baseAddress!, bytesPerRow: bytesPerRow)
        }
        for row in 0..<height { // nothing past the end of a row
            XCTAssertTrue(buffer[(row * bytesPerRow + 4 * width)..<((row + 1) * bytesPerRow)].allSatisfy { $0 == 200 })
        }
        return (0..<(width * height)).flatMap { pixel -> ArraySlice<UInt8> in
            let start = pixel / width * bytesPerRow + pixel % width * 4
            return buffer[start..<(start + 3)]
        }
    }

    func testReadsWhatTheServerWrote() {
        XCTAssertEqual([drawing.width, drawing.height], [160, 120])
        XCTAssertEqual(drawing.framesPerSecond, 59.94)
        XCTAssertEqual(drawing.sourceFrames, [7, 8, 9, 10, 11])
        XCTAssertEqual(drawing.shapes.map(\.count), [6, 6, 6, 6, 3])
    }

    func testPatchesAreTheSamePixels() throws {
        let expected = try pixels(fixture["expected"]!.arrayValue![4]["bgr"])
        let result = painted(4, over: try pixels(fixture["background_bgr"]))
        XCTAssertLessThanOrEqual(zip(result, expected).map { abs(Int($0) - Int($1)) }.max()!, 1)
    }

    /// Lines and circles are where OpenCV has them: a pixel may only differ along their edges, by one.
    func testLinesAndCirclesAreInTheSamePlaces() throws {
        let background = try pixels(fixture["background_bgr"])
        for number in 0..<4 {
            let picture = fixture["expected"]!.arrayValue![number]
            let name = picture["name"]!.stringValue!
            let expected = try pixels(picture["bgr"])
            let result = painted(number, over: background)
            func changed(_ picture: [UInt8]) -> [Bool] {
                (0..<(picture.count / 3)).map { pixel in
                    (0..<3).contains { abs(Int(picture[3 * pixel + $0]) - Int(background[3 * pixel + $0])) > 60 }
                }
            }
            let (ours, theirs) = (changed(result), changed(expected))
            func hasNeighbor(_ pixel: Int, in picture: [Bool]) -> Bool {
                let (x, y) = (pixel % drawing.width, pixel / drawing.width)
                // at the picture's edge the neighbor may be outside it
                return x == 0 || y == 0 || x == drawing.width - 1 || y == drawing.height - 1 || (max(0, y - 1)...min(drawing.height - 1, y + 1)).contains { row in
                    (max(0, x - 1)...min(drawing.width - 1, x + 1)).contains { picture[row * drawing.width + $0] }
                }
            }
            let apart = ours.indices.filter {
                ours[$0] && !hasNeighbor($0, in: theirs) || theirs[$0] && !hasNeighbor($0, in: ours)
            }
            XCTAssertEqual(apart, [], "\(name): drawn more than one pixel away")
            let different = ours.indices.filter { ours[$0] != theirs[$0] }.count
            XCTAssertLessThan(Double(different), 0.2 * Double(theirs.filter { $0 }.count), name)
        }
    }

    func testRefusesWhatItDoesNotUnderstand() throws {
        func json(format: Int = 1, shapes: String) -> Data {
            Data(#"{"format":\#(format),"width":4,"height":4,"fps":60,"patches":[],"frames":[{"source":0,"shapes":\#(shapes)}]}"#.utf8)
        }
        XCTAssertNoThrow(try ReviewDrawing(json: json(shapes: "[1,2,2,1,-1,255,0]")))
        for shapes in ["[0,1,2]", "[9]", "[2,0,1,1]"] {
            XCTAssertThrowsError(try ReviewDrawing(json: json(shapes: shapes))) {
                XCTAssertEqual($0 as? ReviewDrawing.Failure, .damaged(frame: 0))
            }
        }
        XCTAssertThrowsError(try ReviewDrawing(json: json(format: 2, shapes: "[]"))) {
            XCTAssertEqual($0 as? ReviewDrawing.Failure, .unknownFormat(2))
        }
    }
}
