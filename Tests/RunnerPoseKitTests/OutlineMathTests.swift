import XCTest
@testable import RunnerPoseKit

final class OutlineMathTests: XCTestCase {
    func testTheRegionIsTheBoxWithHalfABoxAroundItInsideTheFrame() {
        XCTAssertEqual(
            OutlineMath.region(around: BBox(x1: 100.5, y1: 200, x2: 140.5, y2: 300), width: 1920, height: 1080),
            [80, 150, 161, 350]
        )
        XCTAssertEqual(
            OutlineMath.region(around: BBox(x1: 10, y1: 1000, x2: 110, y2: 1080), width: 120, height: 1080),
            [0, 960, 120, 1080]
        )
        XCTAssertNil(OutlineMath.region(around: BBox(x1: 300, y1: 0, x2: 320, y2: 50), width: 120, height: 1080))
    }

    func testALetterboxIsCentredOnGrey() {
        // 4 x 2, one grey level per pixel, into 8 x 8: twice as large, two rows of grey above and below
        let picture: [UInt8] = [0, 40, 80, 120, 160, 200, 240, 255].flatMap { [$0, $0, $0, 255] }
        var input = [UInt8](repeating: 1, count: 8 * 8 * 4)
        let box = OutlineMath.drawLetterbox(
            picture, rowBytes: 16, roi: [0, 0, 4, 2], into: &input, rowBytes: 32, side: 8
        )
        XCTAssertEqual([box.width, box.height, box.left, box.top], [8, 4, 0, 2])
        XCTAssertEqual(box.gain, 2)
        let grey = (0..<8).map { row in (0..<8).map { Int(input[row * 32 + $0 * 4]) } }
        for row in [0, 1, 6, 7] { XCTAssertEqual(grey[row], [Int](repeating: 114, count: 8)) }
        // as cv2.resize(..., cv2.INTER_LINEAR)
        XCTAssertEqual(grey[2], [0, 10, 30, 50, 70, 90, 110, 120])
        XCTAssertEqual(grey[5], [160, 170, 190, 210, 230, 244, 251, 255])
    }

    /// Rows of x1 y1 x2 y2 score class.
    private func runner(_ rows: [[Float]]) -> Int? {
        OutlineMath.runner(
            in: rows.flatMap { $0 }, count: rows.count, rowStride: 6,
            letterbox: .init(width: 100, height: 100, side: 100), width: 100, height: 100,
            runnerBox: BBox(x1: 20, y1: 20, x2: 60, y2: 60)
        )?.row
    }

    func testTheRunnerIsThePersonThatOverlapsTheTrackedBoxMost() {
        let bystander: [Float] = [50, 50, 90, 90, 0.9, 0], athlete: [Float] = [22, 20, 60, 58, 0.5, 0]
        XCTAssertEqual(runner([bystander, athlete]), 1)
        XCTAssertNil(runner([[22, 20, 60, 58, 0.9, 32]]), "a ball")
        XCTAssertNil(runner([[70, 70, 90, 90, 0.9, 0]]), "someone else")
        // a seated runner is less sure, but must then overlap more
        XCTAssertEqual(runner([[22, 20, 60, 58, 0.15, 0]]), 0)
        XCTAssertNil(runner([[45, 45, 80, 80, 0.15, 0]]))
        XCTAssertNil(runner([[22, 20, 60, 58, 0.05, 0]]))
    }

    func testAMaskIsTheEnlargedMapInsideTheBox() {
        // prototype 0 is above 0 in the right half of 4 x 4, the other 31 do not count
        var prototypes = [Float](repeating: 0, count: 32 * 16)
        for y in 0..<4 { for x in 0..<4 { prototypes[y * 4 + x] = x < 2 ? -1 : 1 } }
        var coefficients = [Float](repeating: 0, count: 32)
        coefficients[0] = 1
        let mask = OutlineMath.mask(
            coefficients: coefficients, prototypes: prototypes, planeStride: 16, rowStride: 4, side: 4,
            width: 8, height: 8, box: BBox(x1: 0, y1: 2, x2: 7, y2: 4)
        )
        let expected = (0..<64).map { (2..<4).contains($0 / 8) && (4..<7).contains($0 % 8) }
        XCTAssertEqual(mask, expected)
        XCTAssertEqual(OutlineMath.runs(mask), [20, 3, 5, 3, 33])
        XCTAssertEqual(OutlineMath.runs([true, true, false]), [0, 2, 1])
    }
}
