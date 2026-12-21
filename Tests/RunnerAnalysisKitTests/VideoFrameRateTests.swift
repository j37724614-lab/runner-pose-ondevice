import XCTest
@testable import RunnerAnalysisKit

/// The fixtures and the rates Server's `cv2.CAP_PROP_FPS` reads for them come from
/// scripts/parity/make_video_frame_rate_fixtures.py.
final class VideoFrameRateTests: XCTestCase {
    /// Session fc3e06f7's case: samples of 1/24 s, a header 50 ms longer. AVFoundation's
    /// nominalFrameRate reads about 21.4 for this file; Server reads 24.
    func testHeaderLongerThanItsSamplesStillReadsTwentyFour() async throws {
        let rate = try await measured("header_longer_24fps")

        XCTAssertEqual(rate.fps, 24, accuracy: 1e-9)
        XCTAssertEqual(rate.frameCount, 10)
    }

    /// Variable frame rate: the average over the samples, as FFmpeg's avg_frame_rate.
    func testVariableRateIsTheAverageOverTheSamples() async throws {
        let rate = try await measured("variable_rate")

        XCTAssertEqual(rate.fps, 720.0 / 17.0, accuracy: 1e-9)
        XCTAssertEqual(rate.frameCount, 12)
    }

    func testNoTimingGivesNil() {
        XCTAssertNil(VideoFrameRate(sampleCount: 0, totalDuration: 1))
        XCTAssertNil(VideoFrameRate(sampleCount: 10, totalDuration: 0))
        XCTAssertNil(VideoFrameRate(sampleCount: 10, totalDuration: .nan))
    }

    private func measured(_ name: String) async throws -> VideoFrameRate {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: name,
            withExtension: "mp4",
            subdirectory: "Fixtures/video_frame_rate"
        ))
        let rate = try await VideoFrameRate.measure(url)
        return try XCTUnwrap(rate)
    }
}
