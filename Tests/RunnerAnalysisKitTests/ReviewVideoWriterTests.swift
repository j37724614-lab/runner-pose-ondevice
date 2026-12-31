import AVFoundation
import LongJumpKit
import XCTest
@testable import RunnerAnalysisKit

final class ReviewVideoWriterTests: XCTestCase {
    /// 12 pictures of 1/60 s, all of one grey per picture.
    private var video: URL!
    private var result: URL!

    override func setUp() async throws {
        let folder = FileManager.default.temporaryDirectory
        video = folder.appendingPathComponent("\(UUID()).mp4")
        result = folder.appendingPathComponent("\(UUID()).mp4")
        try await Self.film(to: video)
    }

    override func tearDown() {
        for file in [video, result] { try? FileManager.default.removeItem(at: file!) }
    }

    func testWritesThePicturesTheDrawingNames() async throws {
        try await ReviewVideoWriter.write(try drawing(of: [3, 4, 5, 6]), over: video, to: result)

        let measured = try await VideoFrameRate.measure(result)
        let rate = try XCTUnwrap(measured)
        XCTAssertEqual(rate.frameCount, 4)
        XCTAssertEqual(rate.fps, 59.97, accuracy: 0.1)
        let first = try await FirstPicture.read(from: result)
        XCTAssertEqual(first.width, 320)
        XCTAssertEqual(first.height, 240)
    }

    func testAVideoThatEndsTooEarlyLeavesNothing() async throws {
        do {
            try await ReviewVideoWriter.write(try drawing(of: [10, 11, 12]), over: video, to: result)
            XCTFail("picture 12 does not exist")
        } catch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: result.path))
        }
    }

    func testAnotherSizeIsRefused() async throws {
        do {
            try await ReviewVideoWriter.write(try drawing(of: [1], width: 640), over: video, to: result)
            XCTFail("the video is 320 wide")
        } catch ReviewVideoWriter.Failure.differentVideo {}
    }

    private func drawing(of frames: [Int], width: Int = 320) throws -> ReviewDrawing {
        let red = 255 << 16
        let pictures = frames.map { #"{"source":\#($0),"shapes":[1,160,120,20,-1,\#(red),1]}"# }
        return try ReviewDrawing(json: Data("""
        {"format":1,"width":\(width),"height":240,"fps":59.97,"patches":[],"frames":[\(pictures.joined(separator: ","))]}
        """.utf8))
    }

    private static func film(to url: URL) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 240,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 240,
        ])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for number in 0..<12 {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 1_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, try XCTUnwrap(adaptor.pixelBufferPool), &buffer)
            let picture = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(picture, [])
            memset(
                CVPixelBufferGetBaseAddress(picture), Int32(number * 20),
                CVPixelBufferGetBytesPerRow(picture) * CVPixelBufferGetHeight(picture)
            )
            CVPixelBufferUnlockBaseAddress(picture, [])
            XCTAssertTrue(adaptor.append(picture, withPresentationTime: CMTime(value: Int64(number), timescale: 60)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }
}
