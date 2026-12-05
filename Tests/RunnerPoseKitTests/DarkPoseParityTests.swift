import CoreML
import XCTest
import simd
@testable import RunnerPoseKit

/// `HeatmapDecoder` (get_max_preds + DarkPose blur/Taylor + inverse affine) must match
/// `get_final_preds_dark` to sub-pixel on the fixture heatmaps (規劃書 §05 P1 acceptance).
final class DarkPoseParityTests: XCTestCase {

    /// Acceptance threshold (規劃書 §09 精度: target < 2 px overall; the port itself
    /// must be much tighter than the model error).
    let maxJointErrorPx = 0.5

    func testFastPeaksReadsFloat32BackingWithoutFlattening() throws {
        let heatmap = try MLMultiArray(
            shape: [1, 2, 4, 5].map { NSNumber(value: $0) },
            dataType: .float32
        )
        let pointer = heatmap.dataPointer.bindMemory(to: Float.self, capacity: heatmap.count)
        for index in 0..<heatmap.count { pointer[index] = 0 }
        pointer[1 * 5 + 2] = 0.9
        pointer[1 * 5 + 3] = 0.8 // joint 0: quarter-pixel moves right
        let jointStride = 4 * 5
        pointer[jointStride + 2 * 5 + 3] = 0.9
        pointer[jointStride + 3 * 5 + 3] = 0.8 // joint 1: quarter-pixel moves down

        let peaks = HeatmapDecoder.fastPeaks(heatmap, joints: 2, height: 4, width: 5)

        XCTAssertEqual(peaks.coords[0].x, 2.25)
        XCTAssertEqual(peaks.coords[0].y, 1.0)
        XCTAssertEqual(peaks.maxVals[0], 0.9, accuracy: 0.0001)
        XCTAssertEqual(peaks.coords[1].x, 3.0)
        XCTAssertEqual(peaks.coords[1].y, 2.25)
        XCTAssertEqual(peaks.maxVals[1], 0.9, accuracy: 0.0001)
    }

    func testDecodeMatchesPipeline() throws {
        if skipIfNoFixtures() { return }
        let cfg = Config()
        let decoder = HeatmapDecoder(config: cfg)

        for name in Fixtures.names() {
            let g = try Fixtures.geometry(name)
            let heat = try Fixtures.heatmap(name)
            let expected = try Fixtures.keypoints(name)

            let joints = decoder.decode(
                heatmap: heat,
                center: SIMD2(g.center[0], g.center[1]),
                scale: SIMD2(g.scale[0], g.scale[1])
            )
            XCTAssertEqual(joints.count, 23, "\(name)")

            var worst = 0.0
            for j in 0..<23 {
                let dx = joints[j].x - expected[j][0]
                let dy = joints[j].y - expected[j][1]
                let d = (dx * dx + dy * dy).squareRoot()
                worst = max(worst, d)
                XCTAssertLessThan(
                    d, maxJointErrorPx,
                    "\(name) joint \(JointName(rawValue: j)!) off by \(String(format: "%.3f", d)) px"
                )
            }
            print("✓ \(name): worst joint error \(String(format: "%.3f", worst)) px")
        }
    }

    /// The pieces in isolation, so a failure points at blur vs Taylor vs affine.
    func testTaylorRefineIsBounded() {
        // A clean 2D Gaussian bump: Taylor refine should pull argmax toward the true centre.
        let H = 96, W = 72
        var hm = [Double](repeating: 0, count: H * W)
        let cx = 30.4, cy = 44.7, sigma = 2.0
        for y in 0..<H {
            for x in 0..<W {
                let r2 = pow(Double(x) - cx, 2) + pow(Double(y) - cy, 2)
                hm[y * W + x] = exp(-r2 / (2 * sigma * sigma))
            }
        }
        for i in 0..<hm.count { hm[i] = Foundation.log(min(max(hm[i], 1e-10), 50)) }
        let refined = HeatmapDecoder.darkTaylor(hm, height: H, width: W, coord: SIMD2(30, 45))
        XCTAssertEqual(refined.x, cx, accuracy: 0.15)
        XCTAssertEqual(refined.y, cy, accuracy: 0.15)
    }
}
