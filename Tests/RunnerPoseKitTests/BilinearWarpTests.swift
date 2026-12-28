import Foundation
import XCTest
@testable import RunnerPoseKit

/// `BilinearWarp` must give the pixels Server's `cv2.warpAffine` gives, every one of them.
/// Fixture: scripts/parity/dump_bilinear_crop_fixture.py.
final class BilinearWarpTests: XCTestCase {
    private struct Fixture: Decodable {
        struct Source: Decodable {
            var width, height: Int
            var bgr: Data
        }
        struct Case: Decodable {
            var name: String
            var width, height: Int
            var scale, offset: [Double]
            var bgr: Data
        }
        var source: Source
        var cases: [Case]
    }

    func testCropsLikeOpenCV() throws {
        let url = try XCTUnwrap(
            Bundle.module.url(forResource: "Fixtures", withExtension: nil)?
                .appendingPathComponent("bilinear_crop/cases.json")
        )
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
        XCTAssertFalse(fixture.cases.isEmpty)
        // Rows longer than the pixels, as pixel buffers have.
        let sourceRowBytes = fixture.source.width * 4 + 20
        let source = bgra(fixture.source.bgr, width: fixture.source.width, rowBytes: sourceRowBytes)
        for c in fixture.cases {
            let cropRowBytes = c.width * 4 + 12
            var crop = [UInt8](repeating: 7, count: c.height * cropRowBytes)
            BilinearWarp.warpBGRA(
                source: source, sourceWidth: fixture.source.width, sourceHeight: fixture.source.height,
                sourceRowBytes: sourceRowBytes,
                crop: &crop, cropWidth: c.width, cropHeight: c.height, cropRowBytes: cropRowBytes,
                scale: (c.scale[0], c.scale[1]), offset: (c.offset[0], c.offset[1])
            )
            XCTAssertEqual(crop, bgra(c.bgr, width: c.width, rowBytes: cropRowBytes), c.name)
        }
    }

    /// Opaque BGRA rows of `rowBytes`, the unused end of each filled with 7.
    private func bgra(_ bgr: Data, width: Int, rowBytes: Int) -> [UInt8] {
        let bgr = [UInt8](bgr)
        var out = [UInt8](repeating: 7, count: bgr.count / (width * 3) * rowBytes)
        for i in 0..<bgr.count / 3 {
            let start = i / width * rowBytes + i % width * 4
            out[start..<start + 4] = [bgr[i * 3], bgr[i * 3 + 1], bgr[i * 3 + 2], 255]
        }
        return out
    }
}
