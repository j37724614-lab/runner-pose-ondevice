import XCTest
@testable import RunnerPoseKit

/// The start/end-line gate (Server parity): which frames of a run come out, and when. A frame it
/// never hands back is never posed, so these are also the frames the pose model is spared.
final class StartEndGateTests: XCTestCase {
    func testWithoutLinesEveryFrameIsReleasedAtOnce() {
        var gate = StartEndGate<Int>(region: nil)
        XCTAssertTrue(gate.hasStarted)
        XCTAssertEqual(gate.admit(0, box: box(at: -50)), [0])
        XCTAssertEqual(gate.admit(1, box: box(at: 5000)), [1])
        XCTAssertFalse(gate.hasEnded)
    }

    func testStartReleasesTheLastFivePreRollFramesAndTheThreeThatConfirmIt() {
        var gate = StartEndGate<Int>(region: lines)
        // Frames 0...7 are before the start line, 8... past it.
        for frame in 0..<10 {
            XCTAssertEqual(gate.admit(frame, box: box(at: Double(frame * 10 - 75))), [], "frame \(frame)")
            XCTAssertFalse(gate.hasStarted)
        }
        XCTAssertEqual(gate.admit(10, box: box(at: 25)), [3, 4, 5, 6, 7, 8, 9, 10])
        XCTAssertTrue(gate.hasStarted)
        XCTAssertEqual(gate.admit(11, box: box(at: 35)), [11])
    }

    func testAFrameThatDoesNotAdvanceRestartsTheConfirmation() {
        var gate = StartEndGate<Int>(region: lines)
        XCTAssertEqual(gate.admit(0, box: box(at: 10)), [])
        XCTAssertEqual(gate.admit(1, box: box(at: 20)), [])
        XCTAssertEqual(gate.admit(2, box: box(at: 20)), [], "no advance: 0 and 1 are dropped")
        XCTAssertEqual(gate.admit(3, box: box(at: 30)), [])
        XCTAssertEqual(gate.admit(4, box: box(at: 40)), [2, 3, 4])
    }

    func testSteppingBackBehindTheLineDropsTheFramesPastIt() {
        var gate = StartEndGate<Int>(region: lines)
        XCTAssertEqual(gate.admit(0, box: box(at: -10)), [])
        XCTAssertEqual(gate.admit(1, box: box(at: 10)), [])
        XCTAssertEqual(gate.admit(2, box: box(at: -5)), [])
        XCTAssertEqual(gate.admit(3, box: box(at: 10)), [])
        XCTAssertEqual(gate.admit(4, box: box(at: 20)), [])
        XCTAssertEqual(gate.admit(5, box: box(at: 30)), [0, 2, 3, 4, 5])
    }

    func testTheFirstFrameAtTheEndLineIsTheLastOneReleased() {
        var gate = StartEndGate<Int>(region: lines)
        _ = gate.admit(0, box: box(at: 10))
        _ = gate.admit(1, box: box(at: 20))
        XCTAssertEqual(gate.admit(2, box: box(at: 30)), [0, 1, 2])
        XCTAssertFalse(gate.hasEnded)
        XCTAssertEqual(gate.admit(3, box: box(at: 1000)), [3])
        XCTAssertTrue(gate.hasEnded)
        XCTAssertEqual(gate.admit(4, box: box(at: 1010)), [])
    }

    func testARunConfirmedPastTheEndLineEndsThere() {
        var gate = StartEndGate<Int>(region: lines)
        _ = gate.admit(0, box: box(at: 400))
        _ = gate.admit(1, box: box(at: 800))
        XCTAssertEqual(gate.admit(2, box: box(at: 1200)), [0, 1, 2])
        XCTAssertTrue(gate.hasEnded)
    }

    func testARegionWithoutUsableLinesReleasesNothing() {
        var gate = StartEndGate<Int>(region: RunnerRegionOfInterest(points: []))
        for frame in 0..<5 {
            XCTAssertEqual(gate.admit(frame, box: box(at: Double(frame * 10))), [])
        }
        XCTAssertFalse(gate.hasStarted)
    }

    /// Start line at x = 100, end line at x = 1100: projection 0...1000 along x.
    private let lines = RunnerRegionOfInterest(points: [
        .init(x: 100, y: 0), .init(x: 1100, y: 0), .init(x: 1100, y: 200), .init(x: 100, y: 200),
    ])

    /// A box whose bottom centre projects to `projection` on `lines`.
    private func box(at projection: Double) -> BBox {
        BBox(x1: 100 + projection - 20, y1: 0, x2: 100 + projection + 20, y2: 100)
    }
}
