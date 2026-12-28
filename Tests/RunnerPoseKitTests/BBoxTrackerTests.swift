import XCTest
@testable import RunnerPoseKit

/// The runner's box in the frames the detector skips (`Config.detectorCadence`).
final class BBoxTrackerTests: XCTestCase {
    private func box(_ x: Double) -> BBox { BBox(x1: x, y1: 100, x2: x + 40, y2: 220) }

    func testBoxBetweenTwoDetectionsIsHalfway() {
        var tracker = BBoxTracker()
        tracker.observe(box: box(100), frame: 10)
        XCTAssertEqual(tracker.between(frame: 11, next: (12, box(130))), box(115))
    }

    func testLocksAfterFiveDetectionsAndStartsOverAfterAReset() {
        var tracker = BBoxTracker()
        for frame in 1...4 { tracker.observe(box: box(Double(frame) * 10), frame: frame) }
        XCTAssertFalse(tracker.isLocked)
        tracker.observe(box: box(50), frame: 5)
        XCTAssertTrue(tracker.isLocked)
        tracker.reset()
        tracker.observe(box: box(60), frame: 6)
        XCTAssertFalse(tracker.isLocked)
    }
}
