import Foundation
import XCTest
@testable import RunnerPoseKit

/// ByteTracker against Ultralytics' BYTETracker with Server's bytetrack.yaml, on the detections
/// scripts/parity/dump_bytetrack_fixture.py recorded: YOLO26-L 640 boxes on five videos and seeded
/// synthetic crowds, low-score boxes included.
final class ByteTrackerTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Case: Decodable {
            struct Frame: Decodable {
                var detections: [[Double]]  // x1 y1 x2 y2 conf
                var tracks: [[Double]]      // x1 y1 x2 y2 id score
            }
            var name: String
            var frames: [Frame]
        }
        var cases: [Case]
    }

    private func fixture() throws -> Fixture {
        guard let url = Bundle.module.url(forResource: "cases", withExtension: "json", subdirectory: "Fixtures/bytetrack") else {
            throw XCTSkip("bytetrack fixture not generated")
        }
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testTracksMatchUltralytics() throws {
        let cases = try fixture().cases
        XCTAssertGreaterThan(cases.count, 10)
        var frames = 0, worst = 0.0
        for testCase in cases {
            let tracker = ByteTracker()
            for (index, frame) in testCase.frames.enumerated() {
                let detections = frame.detections.map {
                    Detection(box: BBox(x1: $0[0], y1: $0[1], x2: $0[2], y2: $0[3]), confidence: $0[4])
                }
                let tracks = tracker.update(detections)
                let place = "\(testCase.name) frame \(index)"
                XCTAssertEqual(tracks.map(\.id), frame.tracks.map { Int($0[4]) }, place)
                guard tracks.count == frame.tracks.count else { return }
                for (track, expected) in zip(tracks, frame.tracks) {
                    let box = [track.box.x1, track.box.y1, track.box.x2, track.box.y2]
                    for k in 0..<4 { worst = max(worst, abs(box[k] - expected[k])) }
                    XCTAssertEqual(track.score, expected[5], accuracy: 1e-6, place)
                }
                frames += 1
            }
        }
        // float32 boxes a few hundred pixels across: the last bits differ, never a pixel.
        XCTAssertLessThan(worst, 1e-3, "largest box difference \(worst) px")
        print("ByteTracker: \(frames) frames, largest box difference \(worst) px")
    }

    /// A frame the detector skipped: told about it, the tracker looks for the runner two steps on
    /// and its box stays on them; not told, it falls behind.
    func testAdvanceKeepsPaceWithASkippedFrame() throws {
        func center(tellingTheTracker: Bool) throws -> Double {
            let tracker = ByteTracker()
            var last: ByteTracker.Track?
            for frame in 0...12 {
                if frame > 6, !frame.isMultiple(of: 2) {
                    if tellingTheTracker { tracker.advance() }
                    continue
                }
                let x = 100 + 12 * Double(frame)
                let tracks = tracker.update([Detection(box: BBox(x1: x, y1: 100, x2: x + 40, y2: 220), confidence: 0.9)])
                last = try XCTUnwrap(tracks.first)
                XCTAssertEqual(last?.id, 1)
            }
            return try XCTUnwrap(last).box.centerX
        }
        let truth = 100.0 + 12 * 12 + 20
        XCTAssertEqual(try center(tellingTheTracker: true), truth, accuracy: 2)
        XCTAssertGreaterThan(truth - (try center(tellingTheTracker: false)), 3)
    }

    /// What is tried on the tracker after a copy leaves the copy as it was.
    func testACopyGoesOnFromWhereItWasTaken() {
        func person(_ x: Double) -> [Detection] {
            [Detection(box: BBox(x1: x, y1: 100, x2: x + 40, y2: 220), confidence: 0.9)]
        }
        let tracker = ByteTracker(), reference = ByteTracker()
        for frame in 0...5 {
            _ = tracker.update(person(Double(frame) * 10))
            _ = reference.update(person(Double(frame) * 10))
        }
        let copy = tracker.copy()
        tracker.advance()
        _ = tracker.update(person(400))
        XCTAssertEqual(copy.update(person(60)), reference.update(person(60)))
    }

    /// Server's rule for a track the detector misses: the id stays and returns with the person.
    func testMissedFramesKeepTheID() {
        let tracker = ByteTracker()
        func person(_ x: Double, _ score: Double = 0.9) -> [Detection] {
            [Detection(box: BBox(x1: x, y1: 100, x2: x + 40, y2: 220), confidence: score)]
        }
        let first = tracker.update(person(100))
        XCTAssertEqual(first.map(\.id), [1])
        for f in 1..<5 { XCTAssertEqual(tracker.update(person(100 + Double(f) * 6)).map(\.id), [1]) }
        XCTAssertTrue(tracker.update([]).isEmpty)
        XCTAssertEqual(tracker.update(person(136)).map(\.id), [1])
        // A box under 0.25 never continues a track: weighted by its score its overlap cannot
        // reach the 0.5 the second association asks. Server's frame has no box either.
        XCTAssertTrue(tracker.update(person(142, 0.15)).isEmpty)
        XCTAssertEqual(tracker.update(person(148)).map(\.id), [1])
    }
}
