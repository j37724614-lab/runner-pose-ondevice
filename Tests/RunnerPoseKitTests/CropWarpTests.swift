import CoreVideo
import XCTest
@testable import RunnerPoseKit

/// `CropWarp.makeCrop` cuts the box out where Server's `crop_affine` (gen_kpts_rtmpose.py) does.
/// The pixels themselves are checked in `BilinearWarpTests`.
final class CropWarpTests: XCTestCase {
    func testCropsTheBoxWhereServerDoes() throws {
        let frame = try gradientFrame(width: 640, height: 480)
        let spec = try PoseModelCatalog.spec(named: PoseModelCatalog.serverModelID)
        let box = BBox(x1: 274, y1: 146, x2: 330, y2: 236)
        let crop = try CropWarp(spec: spec, config: Config())
            .makeCrop(from: frame, box: box, frameSize: CGSize(width: 640, height: 480)).crop

        // Server: the taller side x 1.25, widened to 3:4, scaled to 288 x 384.
        let scale = 384 / (box.height * 1.25)
        let offset = (x: 144 - box.centerX * scale, y: 192 - box.centerY * scale)
        var expected = [UInt8](repeating: 0, count: 288 * 384 * 4)
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        CVPixelBufferLockBaseAddress(crop, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(frame, .readOnly)
            CVPixelBufferUnlockBaseAddress(crop, .readOnly)
        }
        BilinearWarp.warpBGRA(
            source: try pixels(frame), sourceWidth: 640, sourceHeight: 480,
            sourceRowBytes: CVPixelBufferGetBytesPerRow(frame),
            crop: &expected, cropWidth: 288, cropHeight: 384, cropRowBytes: 288 * 4,
            scale: (scale, scale), offset: offset
        )
        let actual = try pixels(crop)
        for y in 0..<384 {
            let row = UnsafeBufferPointer(start: actual + y * CVPixelBufferGetBytesPerRow(crop), count: 288 * 4)
            XCTAssertEqual(Array(row), Array(expected[y * 288 * 4..<(y + 1) * 288 * 4]), "row \(y)")
        }
    }

    private func pixels(_ buffer: CVPixelBuffer) throws -> UnsafeMutablePointer<UInt8> {
        try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
    }

    /// Every pixel differs from its neighbours, so a crop that is off by a fraction shows.
    private func gradientFrame(width: Int, height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
        let frame = try XCTUnwrap(buffer)
        CVPixelBufferLockBaseAddress(frame, [])
        defer { CVPixelBufferUnlockBaseAddress(frame, []) }
        let base = try pixels(frame)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = base + y * CVPixelBufferGetBytesPerRow(frame) + x * 4
                pixel[0] = UInt8(x * 7 % 256)
                pixel[1] = UInt8(y * 5 % 256)
                pixel[2] = UInt8((x * 3 + y * 11) % 256)
                pixel[3] = 255
            }
        }
        return frame
    }
}
