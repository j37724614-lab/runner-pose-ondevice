import XCTest
@testable import LongJumpKit

/// A short, flat jump (12-23 14:13 and 14:15) is a flight from the feet leaving the ground to
/// landing; run-up strides and a one-frame box glitch are not.  The same synthetic cases as the
/// server's tests/test_longjump_analysis.py.
final class LowFlatJumpTests: XCTestCase {

    private let groundY = 700.0
    private let boxHeight = 200.0
    private let fps = 60.0

    /// A PoseTrack whose box bottom follows `bottomY` (box height 200 px, 60 fps).
    private func track(_ bottomY: [Double]) -> PoseTrack {
        let count = bottomY.count
        return PoseTrack(
            frames: Array(0..<count),
            timestamps: (0..<count).map { Double($0) / fps },
            jointsXY: Array(repeating: [SIMD2(1000, 600)], count: count),
            jointScores: Array(repeating: [1.0], count: count),
            jointIndex: ["nose": 0],
            boxes: bottomY.map { SIMD4(950, $0 - boxHeight, 1050, $0) }
        )
    }

    /// The feet peak at 0.19 body heights: above 0.15 for 9 frames, off the ground for 33.
    private func lowFlatJump(count: Int = 150) -> [Double] {
        (0..<count).map { frame in
            let f = Double(frame)
            if frame >= 50 && frame <= 70 { return groundY - 1.9 * (f - 50) }
            if frame > 70 && frame <= 90 { return groundY - 38 + 1.9 * (f - 70) }
            return groundY
        }
    }

    func testALowFlatJumpIsTimedFromTheFeetLeavingTheGround() {
        XCTAssertEqual(JumpEventDetection.findFlight(track(lowFlatJump())), 54..<87)
    }

    func testTheFailedAttemptReportTimesTheAirTheWayFindFlightDoes() {
        let (longest, maxRise) = FailedAttempt.airborneProfile(track(lowFlatJump()))
        XCTAssertEqual(longest, 33 / fps, accuracy: 1e-9)
        XCTAssertEqual(maxRise, 0.19, accuracy: 1e-9)
    }

    func testRunUpStridesThatNeverReachTheRiseRatioAreNotAFlight() {
        var bottomY = [Double](repeating: groundY, count: 150)
        for frame in 50..<90 { bottomY[frame] = groundY - 14 }  // 0.07 body heights for 0.67 s
        XCTAssertNil(JumpEventDetection.findFlight(track(bottomY)))
    }

    func testOneNoisyFrameAboveTheRiseRatioDoesNotMakeTheRunUpAFlight() {
        var bottomY = [Double](repeating: groundY, count: 150)
        for frame in 50..<90 { bottomY[frame] = groundY - 14 }
        bottomY[70] = groundY - 40  // one box glitch at 0.2 body heights, shorter than min_rise_s
        XCTAssertNil(JumpEventDetection.findFlight(track(bottomY)))
    }
}
