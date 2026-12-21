import XCTest
@testable import RunnerAnalysisKit

/// Runs the bundled Core ML MotionAGFormer on one real clip and compares it with the
/// Server's PyTorch output for the same input. The Linux host that converts the model
/// has no Core ML runtime, so this is the first place the converted package is run.
/// Skipped when scripts/fetch_models.sh has not staged the package.
final class MotionAGFormerCoreMLParityTests: XCTestCase {
    func testBundledModelMatchesServerPyTorchOnARealClip() async throws {
        try XCTSkipUnless(
            CoreMLMotionAGFormerPredictor.isBundled,
            "\(CoreMLMotionAGFormerPredictor.resourceName) is not staged; run scripts/fetch_models.sh"
        )
        let fixture = try loadFixture()
        XCTAssertEqual(fixture.shape, [1, MotionAGFormer3DProcessor.clipLength, 17, 3])

        let predictor = try CoreMLMotionAGFormerPredictor.bundled()
        let output = try await predictor.predict(input: fixture.input)

        XCTAssertEqual(output.count, fixture.expected.count)
        let gaps = zip(output, fixture.expected).map { abs($0 - $1) }
        let worst = gaps.max() ?? .infinity
        let mean = gaps.reduce(0, +) / Float(max(gaps.count, 1))
        print("MotionAGFormer Core ML vs PyTorch: max \(worst), mean \(mean)")
        // Normalised 3D coordinates span about ±1; fp32 on CPU lands far below this.
        XCTAssertLessThan(worst, 1e-3, "\(fixture.source): mean gap \(mean)")
    }

    private struct Fixture: Decodable {
        var source: String
        var shape: [Int]
        var input: [Float]
        var expected: [Float]
    }

    private func loadFixture() throws -> Fixture {
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "small_ap3d_81",
            withExtension: "json",
            subdirectory: "Fixtures/motionagformer"
        ))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }
}
