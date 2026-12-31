import AVFoundation
import CoreML
import UniformTypeIdentifiers
import XCTest
@testable import RunnerPoseKit

/// A real video in parts, written as the App's RecordingPartsWriter does, read while it grows.
final class LiveVideoFileTests: XCTestCase {
    private static let size = (width: 640, height: 360)
    private static let frameCount = 200
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// Parts of one second, the header first.
    private final class Parts: NSObject, AVAssetWriterDelegate {
        private let lock = NSLock()
        private var parts: [Data] = []
        var all: [Data] { lock.withLock { parts } }

        func assetWriter(
            _ writer: AVAssetWriter, didOutputSegmentData segmentData: Data, segmentType: AVAssetSegmentType
        ) {
            lock.withLock { parts.append(segmentData) }
        }
    }

    /// Where the "runner", a white block on black, is on a frame. Out of view at the start.
    private func block(on frame: Int) -> CGRect? {
        frame < 40 ? nil : CGRect(x: (frame - 40) * 3, y: 100, width: 48, height: 160)
    }

    private func film(codec: AVVideoCodecType) async throws -> [Data] {
        let settings: [String: Any] = [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: Self.size.width,
            AVVideoHeightKey: Self.size.height,
            AVVideoCompressionPropertiesKey: [AVVideoMaxKeyFrameIntervalDurationKey: 1.0],
        ]
        let writer = AVAssetWriter(contentType: .mpeg4Movie)
        writer.outputFileTypeProfile = .mpeg4AppleHLS
        writer.preferredOutputSegmentInterval = CMTime(value: 1, timescale: 1)
        let start = CMTime(value: 10, timescale: 1)
        writer.initialSegmentStartTime = start
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        let parts = Parts()
        writer.add(input)
        writer.delegate = parts
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: start)
        for frame in 0..<Self.frameCount {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 2_000_000) }
            let time = CMTimeAdd(start, CMTime(value: CMTimeValue(frame), timescale: 60))
            XCTAssertTrue(adaptor.append(try picture(of: frame), withPresentationTime: time))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return parts.all
    }

    private func picture(of frame: Int) throws -> CVPixelBuffer {
        var made: CVPixelBuffer?
        CVPixelBufferCreate(
            nil, Self.size.width, Self.size.height, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary, &made
        )
        let buffer = try XCTUnwrap(made)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let bytes = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        memset(bytes, 0, rowBytes * Self.size.height)
        if let block = block(on: frame) {
            for row in Int(block.minY)..<Int(block.maxY) {
                memset(bytes + row * rowBytes + Int(block.minX) * 4, 255, Int(block.width) * 4)
            }
        }
        return buffer
    }

    /// Finds the white block in the picture itself.
    private final class BlockDetector: PersonDetector {
        func detect(_ frame: CVPixelBuffer, frameSize: CGSize) async throws -> [Detection] {
            CVPixelBufferLockBaseAddress(frame, .readOnly)
            defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
            guard let base = CVPixelBufferGetBaseAddress(frame) else { return [] }
            let bytes = base.assumingMemoryBound(to: UInt8.self)
            let row = CVPixelBufferGetBytesPerRow(frame) * 180 // through the middle of the block
            let bright = (0..<CVPixelBufferGetWidth(frame)).filter { bytes[row + $0 * 4 + 1] > 128 }
            guard let left = bright.first, let right = bright.last else { return [] }
            return [Detection(box: BBox(x1: Double(left), y1: 100, x2: Double(right + 1), y2: 260), confidence: 0.9)]
        }

        func warmUp() async {}
    }

    private final class NoNetwork: PoseEstimator {
        let modelID = "none"
        let loadSeconds = 0.0
        func warmUp() async {}
        func predictOutput(crop: CVPixelBuffer) throws -> PoseModelOutput {
            let empty = try MLMultiArray(shape: [1], dataType: .float32)
            return .simcc(x: empty, y: empty)
        }
    }

    /// Every joint in the middle of the crop.
    private struct MiddleDecoder: KeypointDecoder {
        func decode(
            _ output: PoseModelOutput, center: SIMD2<Double>, scale: SIMD2<Double>
        ) throws -> [NativeKeypoint] {
            (0..<26).map { _ in NativeKeypoint(x: center.x, y: center.y, score: 1) }
        }
    }

    private func run(_ video: PosePipeline.Video) async throws -> [RunnerPose] {
        var config = Config()
        config.detectorCadence = 2
        config.runnerSelection = .wholeTrack
        let spec = try PoseModelCatalog.runnableSpec(named: PoseModelCatalog.appModelID)
        let pipeline = PosePipeline(
            config: config, detector: BlockDetector(), modelSpec: spec, poseEstimator: NoNetwork(),
            cropWarp: try CropWarp(spec: spec, config: config), decoder: MiddleDecoder()
        )
        var poses: [RunnerPose] = []
        _ = try await pipeline.run(
            video,
            conditions: RunnerPoseEngine.baseConditions(videoName: "", implementationVariant: "test")
        ) { poses.append($0) }
        return poses
    }

    private func checkReading(codec: AVVideoCodecType) async throws {
        let parts = try await film(codec: codec)
        XCTAssertGreaterThan(parts.count, 3, "a header and a part a second")
        let whole = folder.appendingPathComponent("whole.mp4")
        try parts.reduce(Data(), +).write(to: whole)
        let wholeTimes = try await RunnerPoseEngine.frameTimes(of: whole)
        XCTAssertEqual(wholeTimes.count, Self.frameCount)

        // Part by part: every frame once, with the time and the block it has in the whole video.
        let live = LiveVideo(partsIn: folder)
        var times: [CMTime] = []
        for (number, part) in parts.enumerated() {
            try part.write(to: folder.appendingPathComponent(String(format: "%05d.part", number)), options: .atomic)
            guard number > 0 else { continue }
            _ = try await live.grow()
            try await VideoFrameReader.forEachFrame(url: live.url, after: times.last) { time, picture in
                let seen = try await BlockDetector().detect(picture, frameSize: .zero).first?.box.x1
                let painted = self.block(on: times.count).map { Double($0.minX) }
                XCTAssertEqual(seen == nil, painted == nil, "frame \(times.count)")
                XCTAssertEqual(seen ?? 0, painted ?? 0, accuracy: 1.5, "frame \(times.count)")
                times.append(time)
            }
        }
        XCTAssertEqual(times, wholeTimes)
    }

    func testTheFramesOfAGrowingH264VideoAreThoseOfTheWholeOne() async throws {
        try await checkReading(codec: .h264)
    }

    /// The iPhone's own format: its parts begin with frames that need the part before.
    func testTheFramesOfAGrowingHEVCVideoAreThoseOfTheWholeOne() async throws {
        try await checkReading(codec: .hevc)
    }

    func testTheRunnerIsTheSameWhileFilmingAndAfter() async throws {
        let parts = try await film(codec: .hevc)
        let whole = folder.appendingPathComponent("whole.mp4")
        try parts.reduce(Data(), +).write(to: whole)
        let expected = try await run(.file(whole))
        XCTAssertGreaterThan(expected.filter(\.valid).count, 100)

        let folder = folder!
        let camera = Task {
            for (number, part) in parts.enumerated() {
                let name = String(format: "%05d.part", number)
                try part.write(to: folder.appendingPathComponent(name), options: .atomic)
                try await Task.sleep(nanoseconds: 60_000_000)
            }
            try Data("\(parts.count)".utf8).write(to: folder.appendingPathComponent("finished"), options: .atomic)
        }
        let found = try await run(.live(LiveVideo(partsIn: folder), fps: 60))
        try await camera.value

        XCTAssertEqual(found.map(\.frameIndex), expected.map(\.frameIndex))
        XCTAssertEqual(found.map(\.timestamp), expected.map(\.timestamp))
        XCTAssertEqual(found.map(\.bbox), expected.map(\.bbox))
        XCTAssertEqual(found.map { $0.joints.map(\.x) }, expected.map { $0.joints.map(\.x) })
        XCTAssertEqual(found.map(\.valid), expected.map(\.valid))
    }
}
