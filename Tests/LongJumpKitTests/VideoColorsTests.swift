import XCTest
@testable import LongJumpKit

final class VideoColorsTests: XCTestCase {

    /// Every recorded video's first frame, from what the decoder gives to the server's picture.
    func testFirstFramesAreTheServersPixelByPixel() throws {
        for c in try LongJumpCase.all() {
            let expected = try XCTUnwrap(c.firstFrame())
            let picture = try [UInt8](Data(contentsOf: c.folder.appendingPathComponent("first_frame.nv12")))
            let matrix = c.document["first_frame"]?["matrix"]?.stringValue
            let image = picture.withUnsafeBufferPointer {
                PixelImage(
                    width: expected.width, height: expected.height,
                    luma: $0.baseAddress!, lumaBytesPerRow: expected.width,
                    chroma: $0.baseAddress! + expected.width * expected.height, chromaBytesPerRow: expected.width,
                    matrix: matrix == "bt709" ? .bt709 : .bt601)
            }
            XCTAssertTrue(image == expected, c.name)
        }
    }

    func testRowsMayBePadded() {
        // 2 x 2 pixels of one colour, OpenCV's values for it
        let luma: [UInt8] = [16, 235, 0, 81, 145, 0], chroma: [UInt8] = [90, 240, 0]
        func image(_ matrix: VideoColorMatrix) -> [UInt8] {
            PixelImage(
                width: 2, height: 2, luma: luma, lumaBytesPerRow: 3, chroma: chroma, chromaBytesPerRow: 3,
                matrix: matrix
            ).data
        }
        XCTAssertEqual(image(.bt601), [0, 0, 178, 178, 177, 255, 0, 0, 253, 73, 72, 255])
        XCTAssertEqual(image(.bt709), [0, 0, 200, 174, 203, 255, 0, 23, 255, 69, 98, 255])
    }
}
