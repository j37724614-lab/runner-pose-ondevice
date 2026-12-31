import CoreVideo
import Foundation
import XCTest
@testable import RunnerPoseKit

/// The parts of a video that is still being filmed, and the prescan that follows them.
final class LiveVideoTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - LiveVideo

    private func film(_ files: (name: String, text: String)...) throws {
        for file in files {
            try Data(file.text.utf8).write(to: folder.appendingPathComponent(file.name), options: .atomic)
        }
    }

    private func video(patience: TimeInterval = 2, isHot: @escaping @Sendable () -> Bool = { false }) -> LiveVideo {
        LiveVideo(partsIn: folder, lastPartPatience: patience, isHot: isHot)
    }

    private func joined(_ video: LiveVideo) throws -> String {
        try String(contentsOf: video.url, encoding: .utf8)
    }

    private func assertGrowThrows(
        _ expected: LiveVideo.Failure, _ video: LiveVideo, line: UInt = #line
    ) async throws {
        do {
            _ = try await video.grow()
            XCTFail("grow() has to throw \(expected)", line: line)
        } catch let failure as LiveVideo.Failure {
            XCTAssertEqual(failure, expected, line: line)
        }
    }

    func testJoinsThePartsInOrderAndDeletesThem() async throws {
        let video = video()
        try film(("00000.part", "head"), ("00001.part", "one"))
        var grew = try await video.grow()
        XCTAssertTrue(grew)
        XCTAssertEqual(try joined(video), "headone")

        try film(("00002.part", "two"), ("00003.part", "three"))
        grew = try await video.grow()
        XCTAssertTrue(grew)
        XCTAssertEqual(try joined(video), "headonetwothree")
        XCTAssertNil(video.finishedAt)

        // The last part and `finished` may come together.
        try film(("00004.part", "four"), ("finished", "5"))
        grew = try await video.grow()
        XCTAssertTrue(grew)
        XCTAssertEqual(try joined(video), "headonetwothreefour")
        grew = try await video.grow()
        XCTAssertFalse(grew)
        XCTAssertEqual(video.partCount, 5)
        XCTAssertNotNil(video.finishedAt)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), ["finished", "video.mp4"]
        )

        video.remove()
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    func testWaitsForTheFirstFrames() async throws {
        let video = video()
        try film(("00000.part", "head"))
        let growing = Task { try await video.grow() }
        try await Task.sleep(nanoseconds: 150_000_000)
        try film(("00001.part", "one"))
        let grew = try await growing.value
        XCTAssertTrue(grew)
        XCTAssertEqual(try joined(video), "headone")
    }

    func testStopsWhenTheCameraCannotWriteTheParts() async throws {
        let video = video()
        try film(("00000.part", "head"), ("00001.part", "one"), ("failed", "disk full"))
        try await assertGrowThrows(.notRecorded("disk full"), video)
    }

    func testStopsWhenAPartIsMissing() async throws {
        let video = video()
        try film(("00000.part", "head"), ("00001.part", "one"), ("00003.part", "three"), ("finished", "4"))
        let grew = try await video.grow()
        XCTAssertTrue(grew)
        XCTAssertEqual(try joined(video), "headone")
        try await assertGrowThrows(.incomplete, video)
    }

    func testDoesNotWaitLongForAPartOnceTheRecordingIsOver() async throws {
        let video = video(patience: 0.1)
        try film(("00000.part", "head"), ("00001.part", "one"))
        _ = try await video.grow()
        video.recordingIsOver()
        try await assertGrowThrows(.incomplete, video)
    }

    func testAHotPhoneIsLeftAloneUntilTheRecordingIsFinished() async throws {
        let video = video(isHot: { true })
        try film(("00000.part", "head"), ("00001.part", "one"))
        let growing = Task { try await video.grow() }
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(video.partCount, 0)
        try film(("00002.part", "two"), ("finished", "3"))
        var grew = try await growing.value
        XCTAssertTrue(grew)
        XCTAssertEqual(try joined(video), "headonetwo")
        grew = try await video.grow()
        XCTAssertFalse(grew)
    }

    func testCanBeCancelledWhileItWaits() async throws {
        let video = video()
        let growing = Task { try await video.grow() }
        growing.cancel()
        do {
            _ = try await growing.value
            XCTFail("cancelled")
        } catch is CancellationError {}
    }

    // MARK: - LivePrescan

    private final class NoOneThere: PersonDetector {
        func detect(_ frame: CVPixelBuffer, frameSize: CGSize) async throws -> [Detection] { [] }
        func warmUp() async {}
    }

    /// Random takes in random pieces: the ranges come out as of the whole take, every frame once, in order
    /// and no later than the buffer after it was filmed.
    func testThePrescanInPiecesGivesTheRangesOfTheWholeTake() {
        let config = Config()
        let filter = PrescanFilter(config: config, detector: NoOneThere())
        var random = SystemRandomNumberGenerator()
        for take in 0..<2_000 {
            let fps = [30, 59.94, 60, 120].randomElement(using: &random)!
            let total = Int.random(in: 1...1_500, using: &random)
            let chance = Double.random(in: 0...1, using: &random)
            let hits = stride(from: 0, to: total, by: config.prescanStride).filter { _ in
                Double.random(in: 0...1, using: &random) < chance * chance
            }
            let whole = filter.ranges(around: hits, totalFrames: total, fps: fps)
            let wanted = whole.flatMap { Array($0.startFrame...$0.endFrame) }

            var prescan = LivePrescan(filter: filter, fps: fps)
            var seen = 0
            var given: [Int] = []
            while seen < total {
                let end = min(total, seen + Int.random(in: 1...90, using: &random))
                let ranges = prescan.settle(hits: hits.filter { (seen..<end).contains($0) }, totalFrames: end)
                given += ranges.flatMap { Array($0.startFrame...$0.endFrame) }
                seen = end
                let due = seen - filter.bufferFrames(fps: fps)
                XCTAssertEqual(
                    given.filter { $0 < due }, wanted.filter { $0 < due }, "take \(take): late or wrong at \(seen)"
                )
            }
            XCTAssertEqual(given, wanted, "take \(take)")
            XCTAssertEqual(prescan.result.ranges, whole, "take \(take)")
            XCTAssertEqual(prescan.result.hitCount, hits.count)
            XCTAssertEqual(prescan.result.totalFrames, total)
        }
    }
}
