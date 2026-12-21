import XCTest
@testable import RunnerAnalysisKit

final class Keypoint2DCleanupTests: XCTestCase {
    /// Server's `_smooth_and_constrain_2d` output for two iPad runs of one clip (Mix B and
    /// HRNet 2D), dumped by scripts/parity/dump_keypoint_cleanup_fixture.py.
    func testMatchesServerCleanupOnRealIPadRuns() throws {
        for name in ["ipad_mixb_24fps", "ipad_hrnet_24fps"] {
            let fixture = try loadFixture(name)
            let cleaned = Keypoint2DCleanup.clean(
                points: fixture.points.map { $0.map { SIMD2($0[0], $0[1]) } },
                scores: fixture.scores,
                boxHeights: fixture.boxHeights
            )

            XCTAssertEqual(cleaned.count, fixture.expected.count, name)
            var worst = 0.0
            for (frame, joints) in cleaned.enumerated() {
                for (joint, point) in joints.enumerated() {
                    let expected = fixture.expected[frame][joint]
                    worst = max(worst, ((point.x - expected[0]) * (point.x - expected[0])
                        + (point.y - expected[1]) * (point.y - expected[1])).squareRoot())
                }
            }
            XCTAssertLessThan(worst, 0.01, "\(name): largest gap to Server \(worst) px")
        }
    }

    func testArmsLabelledTheWrongWayRoundAreSwappedBack() {
        // Eight frames with the left arm forward and the right arm back; the last frame
        // carries the two arms' labels swapped.
        let frame: (Bool) -> [SIMD2<Double>] = { swapped in
            var points = Array(repeating: SIMD2<Double>(50, 50), count: 17)
            points[11] = SIMD2(50, 30)
            points[14] = SIMD2(50, 30)
            let forward = [SIMD2<Double>(65, 45), SIMD2<Double>(80, 50)]
            let back = [SIMD2<Double>(35, 45), SIMD2<Double>(20, 50)]
            (points[12], points[13]) = swapped ? (back[0], back[1]) : (forward[0], forward[1])
            (points[15], points[16]) = swapped ? (forward[0], forward[1]) : (back[0], back[1])
            return points
        }
        let input = Array(repeating: frame(false), count: 7) + [frame(true)]

        let corrected = Keypoint2DCleanup.correctArmSwaps(input)

        XCTAssertEqual(corrected[7], frame(false))
    }

    private struct Fixture: Decodable {
        var points: [[[Double]]]
        var scores: [[Double]]
        var boxHeights: [Double]
        var expected: [[[Double]]]

        enum CodingKeys: String, CodingKey {
            case points, scores, expected
            case boxHeights = "box_heights"
        }
    }

    private func loadFixture(_ name: String) throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: name,
            withExtension: "json",
            subdirectory: "Fixtures/keypoint_cleanup"
        ))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }
}
