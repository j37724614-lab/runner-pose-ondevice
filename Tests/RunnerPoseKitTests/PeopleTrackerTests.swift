import CoreMedia
import CoreVideo
import XCTest
@testable import RunnerPoseKit

final class PeopleTrackerTests: XCTestCase {
    func testEverySecondFrameIsDetectedOncePeopleAreKnownAndTheOthersLieBetween() async throws {
        let everyFrame = try await track(cadence: 1) { [Self.runner($0), Self.coach] }
        let everySecond = try await track(cadence: 2) { [Self.runner($0), Self.coach] }

        XCTAssertEqual(everyFrame.detected, Array(0..<20))
        // five detections in a row, then every second frame; the last one waits in vain for the next
        XCTAssertEqual(everySecond.detected, [0, 1, 2, 3, 4, 6, 8, 10, 12, 14, 16, 18, 19])
        XCTAssertEqual(everySecond.settled.filter(\.extrapolated).map(\.frame), [5, 7, 9, 11, 13, 15, 17])
        XCTAssertEqual(everySecond.settled.map(\.frame), Array(0..<20))
        // Both move evenly, so a box between two detections is about the one that was there.
        for (a, b) in zip(everySecond.settled, everyFrame.settled) {
            XCTAssertEqual(a.boxes.count, 2)
            for (a, b) in zip(a.boxes, b.boxes) { XCTAssertEqual(a.centerX, b.centerX, accuracy: 4) }
        }
    }

    /// A frame that was passed over only gets the people of both detections around it.
    func testAFrameIsDetectedAfterAllWhenSomeoneCameOrLeft() async throws {
        let people: (Int) -> [Detection] = { frame in
            (frame < 13 ? [Self.runner(frame)] : []) + (frame >= 7 ? [Self.coach] : [])
        }
        let everyFrame = try await track(cadence: 1, people)
        let everySecond = try await track(cadence: 2, people)

        XCTAssertEqual(everySecond.settled.map(\.frame), Array(0..<20))
        // The coach's track starts with their second detection: frame 8, or 10 of every second frame.
        XCTAssertTrue(everySecond.detected.contains(9))
        XCTAssertTrue(everySecond.detected.contains(13))
        XCTAssertLessThan(everySecond.detected.count, 20)
        for frame in Array(0..<8) + Array(10..<20) {
            XCTAssertEqual(everySecond.settled[frame].boxes.count, everyFrame.settled[frame].boxes.count, "\(frame)")
        }
    }

    func testFramesToReadAgainAreReadTogetherWhenClose() {
        let ranges = WholeTrackPass.ranges(of: [3, 4, 20, 90, 91, 200])
        XCTAssertEqual(ranges.map(\.startFrame), [3, 90, 200])
        XCTAssertEqual(ranges.map(\.endFrame), [20, 91, 200])
        XCTAssertTrue(WholeTrackPass.ranges(of: []).isEmpty)
    }

    // MARK: - A runner passing a coach

    private static let coach = Detection(box: BBox(x1: 1500, y1: 380, x2: 1560, y2: 580), confidence: 0.9)

    private static func runner(_ frame: Int) -> Detection {
        let x = 200 + 12 * Double(frame)
        return Detection(box: BBox(x1: x, y1: 400, x2: x + 80, y2: 600), confidence: 0.9)
    }

    private final class Eyes: PersonDetector {
        let people: (Int) -> [Detection]
        private(set) var detected: [Int] = []

        init(_ people: @escaping (Int) -> [Detection]) { self.people = people }

        /// The frame number is the buffer's width.
        func detect(_ frame: CVPixelBuffer, frameSize: CGSize) async throws -> [Detection] {
            let number = CVPixelBufferGetWidth(frame) - 1
            detected.append(number)
            return people(number)
        }

        func warmUp() async {}
    }

    private func track(
        cadence: Int, _ people: @escaping (Int) -> [Detection]
    ) async throws -> (detected: [Int], settled: [(frame: Int, boxes: [BBox], extrapolated: Bool)]) {
        var config = Config()
        config.detectorCadence = cadence
        let eyes = Eyes(people)
        let tracker = PeopleTracker(config: config, detector: eyes)
        var settled: [PeopleTracker.Settled] = []
        for number in 0..<20 {
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, number + 1, 1, kCVPixelFormatType_32BGRA, nil, &buffer)
            settled += try await tracker.add(DecodedFrame(
                pixelBuffer: try XCTUnwrap(buffer), frameIndex: number,
                timestamp: CMTime(value: CMTimeValue(number), timescale: 60),
                frameSize: CGSize(width: 1920, height: 1080)
            ))
        }
        settled += try await tracker.finish()
        return (eyes.detected, settled.map { ($0.frame.frameIndex, $0.people.map(\.box), $0.extrapolated) })
    }
}
