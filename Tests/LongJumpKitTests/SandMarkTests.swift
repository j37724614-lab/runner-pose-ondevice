import XCTest
@testable import LongJumpKit

/// The sand mark against every recorded server call, and the rules around it on made-up outlines.
final class SandMarkTests: XCTestCase {
    func testFindSandMark() throws {
        var found = 0
        for c in try LongJumpCase.all() {
            for call in try c.calls("sand_surface_y") {
                let y = SandMarkFinder.sandSurfaceY(try c.track(call.arg("track")), try call.arg("index").intValue!)
                XCTAssertEqual(y, call.result.fixtureDouble!, c.name)
            }
            for call in try c.calls("find_sand_mark") {
                checkRule(try call.arg("rule"))
                let mark = SandMarkFinder.findSandMark(
                    track: try c.track(call.arg("track")), sandLandingFrame: try call.arg("sand_landing_frame").intValue!,
                    runSide: try XCTUnwrap(call.arg("run_side").side),
                    homography: try XCTUnwrap(homography(fixture: call.args["homography"])),
                    masks: try XCTUnwrap(c.outlines()))
                XCTAssertEqual(mark, SandMark(fixture: call.result), c.name)
                found += 1
            }
        }
        print("find_sand_mark replayed: \(found)")
        XCTAssertGreaterThan(found, 0)
    }

    private func checkRule(_ v: JSONValue) {
        let rule = SandMarkRule()
        for (key, value) in [
            ("min_joint_score", rule.minJointScore), ("min_column_thickness_ratio", rule.minColumnThicknessRatio),
            ("foot_hand_radius_ratio", rule.footHandRadiusRatio), ("contact_persist_s", rule.contactPersistS),
            ("contact_persist_tolerance", rule.contactPersistTolerance), ("landing_foot_on_sand", rule.landingFootOnSand),
            ("foot_settle_radius", rule.footSettleRadius), ("foot_settle_level", rule.footSettleLevel),
        ] { XCTAssertEqual(v[key]?.fixtureDouble, value, key) }
    }

    func testAMaskIsReadFromItsRuns() {
        // 3 x 2 pixels at (10, 20): one not the runner's, three the runner's, two not
        let mask = RunnerMask(roi: [10, 20, 13, 22], runs: [1, 3, 2])
        XCTAssertEqual(mask, RunnerMask(left: 10, top: 20, mask: BinaryMask(width: 3, height: 2, data: [0, 1, 1, 1, 0, 0])))
        XCTAssertNil(RunnerMask(roi: [10, 20, 13, 22], runs: [1, 3]), "the runs do not fill the area")
    }
}
