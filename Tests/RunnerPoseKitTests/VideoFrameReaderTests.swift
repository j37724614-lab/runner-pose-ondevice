import CoreMedia
import CoreVideo
import CryptoKit
import XCTest
@testable import RunnerPoseKit

/// Reading only some frames of a video gives the same frames, under the same numbers, as reading all.
final class VideoFrameReaderTests: XCTestCase {
    /// 180 frames, a key frame every 30, frames stored out of order (B frames).
    private let video = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("RunnerAnalysisKitTests/Fixtures/video_excerpt/key_frame_every_30.mp4")

    private final class NoOneThere: PersonDetector {
        func detect(_ frame: CVPixelBuffer, frameSize: CGSize) async throws -> [Detection] { [] }
        func warmUp() async {}
    }

    private struct Frame: Equatable {
        var number: Int
        var seconds: Double
        var pixels: String
    }

    private func frameTimes() async throws -> FrameTimes {
        try await PrescanFilter(config: Config(), detector: NoOneThere()).scan(url: video).frameTimes
    }

    private func pixels(_ buffer: CVPixelBuffer) -> String {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        var hash = SHA256()
        for row in 0..<CVPixelBufferGetHeight(buffer) {
            hash.update(bufferPointer: UnsafeRawBufferPointer(
                start: CVPixelBufferGetBaseAddress(buffer)! + row * CVPixelBufferGetBytesPerRow(buffer),
                count: CVPixelBufferGetWidth(buffer) * 4
            ))
        }
        return "\(hash.finalize())"
    }

    private func read(_ ranges: [ClosedRange<Int>], times: FrameTimes) async throws -> [Frame] {
        var frames: [Frame] = []
        try await VideoFrameReader.forEachFrame(
            url: video,
            in: ranges.map { .init(startFrame: $0.lowerBound, endFrame: $0.upperBound) },
            times: times
        ) { frame in
            frames.append(Frame(
                number: frame.frameIndex, seconds: frame.timestamp.seconds, pixels: pixels(frame.pixelBuffer)
            ))
        }
        return frames
    }

    func testTheFramesOfARangeAreThoseOfTheWholeVideo() async throws {
        let times = try await frameTimes()
        let whole = try await read([], times: times)
        XCTAssertEqual(whole.map(\.number), Array(0..<180))

        // The first frames, before and on a key frame, and an end past the last frame.
        let ranges = [0...3, 41...59, 90...90, 150...200]
        let some = try await read(ranges, times: times)
        XCTAssertEqual(some, whole.filter { frame in ranges.contains { $0.contains(frame.number) } })
    }

    func testTheFramesShownAtSomeTimesAreThoseOfTheWholeVideo() async throws {
        let whole = try await read([], times: try await frameTimes())
        let wanted = Array(whole[41...75]) + [whole[90]]
        var frames: [(place: Int, pixels: String)] = []
        try await VideoFrameReader.forEachFrame(url: video, shownAt: wanted.map(\.seconds)) { place, buffer in
            frames.append((place, pixels(buffer)))
        }
        XCTAssertEqual(frames.map(\.place), Array(wanted.indices))
        XCTAssertEqual(frames.map(\.pixels), wanted.map(\.pixels))

        do {
            try await VideoFrameReader.forEachFrame(url: video, shownAt: [whole[41].seconds + 0.004]) { _, _ in }
            XCTFail("no frame is shown then")
        } catch RunnerPoseError.videoUnreadable {}
    }

    func testAMissingFrameStopsTheAnalysis() async throws {
        var withOneMore = try await frameTimes()
        withOneMore.append(CMTime(value: 1_000, timescale: 1))
        do {
            _ = try await read([170...180], times: withOneMore)
            XCTFail("frame 180 is not in the video")
        } catch RunnerPoseError.videoUnreadable {}
    }
}
