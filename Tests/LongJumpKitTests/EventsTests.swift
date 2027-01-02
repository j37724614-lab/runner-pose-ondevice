import XCTest
@testable import LongJumpKit

/// Pose-only event detection replayed against every recorded server call.
final class EventsTests: XCTestCase {

    private func checkBoardRule(_ v: JSONValue, _ c: String) {
        let r = BoardContactRule()
        XCTAssertEqual(v["max_still_speed_per_s"]?.fixtureDouble, r.maxStillSpeedPerS, c)
        XCTAssertEqual(v["toe_off_max_still_speed_per_s"]?.fixtureDouble, r.toeOffMaxStillSpeedPerS, c)
        XCTAssertEqual(v["max_bridge_frames"]?.intValue, r.maxBridgeFrames, c)
        XCTAssertEqual(v["speed_smoothing"]?.intValue, r.speedSmoothing, c)
        XCTAssertEqual(v["max_gap_before_flight"]?.intValue, r.maxGapBeforeFlight, c)
        XCTAssertEqual(v["max_frames_back"]?.intValue, r.maxFramesBack, c)
        XCTAssertEqual(v["adaptive_td_ratio"]?.fixtureDouble, r.adaptiveTdRatio, c)
        XCTAssertEqual(v["adaptive_td_max_disagreement_frames"]?.intValue, r.adaptiveTdMaxDisagreementFrames, c)
        XCTAssertEqual(v["adaptive_valley_lookback_frames"]?.intValue, r.adaptiveValleyLookbackFrames, c)
        XCTAssertEqual(v["adaptive_reference_lookback_frames"]?.intValue, r.adaptiveReferenceLookbackFrames, c)
        XCTAssertEqual(v["adaptive_reference_percentile"]?.fixtureDouble, r.adaptiveReferencePercentile, c)
        XCTAssertEqual(v["adaptive_floor_samples"]?.intValue, r.adaptiveFloorSamples, c)
        XCTAssertEqual(v["fixed_td_min_reference_ratio"]?.fixtureDouble, r.fixedTdMinReferenceRatio, c)
        XCTAssertEqual(v["fixed_td_max_precontact_below_fraction"]?.fixtureDouble, r.fixedTdMaxPrecontactBelowFraction, c)
    }

    private func checkSandRule(_ v: JSONValue, _ c: String) {
        let r = SandLandingRule()
        XCTAssertEqual(v["smoothing"]?.intValue, r.smoothing, c)
        XCTAssertEqual(v["deceleration_smoothing"]?.intValue, r.decelerationSmoothing, c)
        XCTAssertEqual(v["descent_search_after_flight"]?.intValue, r.descentSearchAfterFlight, c)
        XCTAssertEqual(v["search_before_flight_end"]?.intValue, r.searchBeforeFlightEnd, c)
        XCTAssertEqual(v["still_speed_heights_per_s"]?.fixtureDouble, r.stillSpeedHeightsPerS, c)
        XCTAssertEqual(v["still_frames"]?.intValue, r.stillFrames, c)
        XCTAssertEqual(v["max_after_flight_s"]?.fixtureDouble, r.maxAfterFlightS, c)
        XCTAssertEqual(v["max_fall_left_heights"]?.fixtureDouble, r.maxFallLeftHeights, c)
        XCTAssertEqual(v["fall_left_s"]?.fixtureDouble, r.fallLeftS, c)
        XCTAssertEqual(
            v["max_board_side_foot_fall_left_heights"]?.fixtureDouble, r.maxBoardSideFootFallLeftHeights, c)
        XCTAssertEqual(
            v["min_board_side_foot_frames_earlier"]?.intValue, r.minBoardSideFootFramesEarlier, c)
    }

    private func checkTrimRule(_ v: JSONValue, _ c: String) {
        let r = TrimRule()
        XCTAssertEqual(v["coarse_percentile"]?.fixtureDouble, r.coarsePercentile, c)
        XCTAssertEqual(v["fast_ratio"]?.fixtureDouble, r.fastRatio, c)
        XCTAssertEqual(v["slow_ratio"]?.fixtureDouble, r.slowRatio, c)
        XCTAssertEqual(v["slow_hold"]?.intValue, r.slowHold, c)
        XCTAssertEqual(v["settle_window"]?.intValue, r.settleWindow, c)
        XCTAssertEqual(v["rise_ratio"]?.fixtureDouble, r.riseRatio, c)
        XCTAssertEqual(v["rise_hold"]?.intValue, r.riseHold, c)
        XCTAssertEqual(v["speed_smoothing"]?.intValue, r.speedSmoothing, c)
        XCTAssertEqual(v["height_smoothing"]?.intValue, r.heightSmoothing, c)
    }

    private func replay(_ name: String, _ body: (LongJumpCase, RecordedCall) throws -> Void) throws {
        var n = 0
        for c in try LongJumpCase.all() {
            for call in try c.calls(name) {
                try body(c, call)
                n += 1
            }
        }
        print("replayed \(n) \(name) calls")
        XCTAssertGreaterThan(n, 0, name)
    }

    func testTrimEnd() throws {
        try replay("find_trim_end") { c, call in
            checkTrimRule(try call.arg("rule"), c.name)
            let r = JumpEventDetection.findTrimEnd(try c.track(call.arg("track")))
            XCTAssertEqual(r.endIndex, call.result["end_index"]?.intValue, c.name)
            XCTAssertEqual(r.fastSegment, call.result["fast_segment"]?.range, c.name)
            XCTAssertEqual(r.anchorIndex, call.result["anchor_index"]?.intValue, c.name)
            let ref = call.result["reference_speed"]?.fixtureDouble
            XCTAssertEqual(r.referenceSpeed?.bitPattern, ref?.bitPattern, c.name)
        }
    }

    func testFlight() throws {
        try replay("find_flight") { c, call in
            let rule = try call.arg("rule")
            XCTAssertEqual(rule["min_flight_s"]?.fixtureDouble, FlightRule().minFlightS)
            XCTAssertEqual(rule["rise_ratio"]?.fixtureDouble, FlightRule().riseRatio)
            XCTAssertEqual(rule["lift_ratio"]?.fixtureDouble, FlightRule().liftRatio)
            XCTAssertEqual(rule["min_rise_s"]?.fixtureDouble, FlightRule().minRiseS)
            XCTAssertEqual(rule["ground_reach_s"]?.fixtureDouble, FlightRule().groundReachS)
            XCTAssertEqual(JumpEventDetection.findFlight(try c.track(call.arg("track"))), call.result.range, c.name)
        }
        try replay("flight_apex") { c, call in
            let flight = try XCTUnwrap(call.arg("flight").range)
            XCTAssertEqual(
                JumpEventDetection.flightApex(bottomY: try call.arg("bottom_y").doubles, flight: flight),
                call.result.intValue, c.name)
        }
    }

    func testSandLanding() throws {
        try replay("find_sand_landing") { c, call in
            checkSandRule(try call.arg("rule"), c.name)
            let got = JumpEventDetection.findSandLanding(
                bottomY: try call.arg("bottom_y").doubles, flight: try XCTUnwrap(call.arg("flight").range),
                boxHeights: try call.arg("box_heights").doubles, fps: try XCTUnwrap(call.arg("fps").fixtureDouble))
            XCTAssertEqual(got, call.result.intValue, c.name)
        }
        try replay("board_side_foot_landing") { c, call in
            checkSandRule(try call.arg("rule"), c.name)
            let got = JumpEventDetection.boardSideFootLanding(
                try c.track(call.arg("track")), landing: try XCTUnwrap(call.arg("landing").intValue),
                flight: try XCTUnwrap(call.arg("flight").range))
            XCTAssertEqual(got, call.result.intValue, c.name)
        }
        try replay("review_sand_landing") { c, call in
            checkSandRule(try call.arg("rule"), c.name)
            let got = JumpEventDetection.reviewSandLanding(
                try call.arg("sand_index").intValue, flight: try XCTUnwrap(call.arg("flight").range),
                fps: try XCTUnwrap(call.arg("fps").fixtureDouble))
            XCTAssertEqual(got, call.result.arrayValue?.compactMap(\.stringValue), c.name)
        }
    }

    /// The jump of 2026-12-23 14:07 filmed again by an iPad, frames 148-192: the fall slows from 7 to 4 px a
    /// frame at 175, with the foot still in the air (y2 610, 16 px to go), and stops at 179.
    func testSandLandingIsNotASlowerFallWhileTheFeetStillComeDown() {
        let bottomY: [Double] = [
            592, 588.5, 585, 581.5, 578, 578, 578, 576.5, 575, 572, 569, 567, 565, 565, 565,
            567, 569, 572, 575, 578.5, 582, 585, 588, 590, 592, 599, 606, 610, 614, 618,
            622, 624, 626, 625.5, 625, 625, 625, 624.5, 624, 623.5, 623, 624, 625, 624.5,
            624,
        ]
        let landing = JumpEventDetection.findSandLanding(
            bottomY: bottomY, flight: 0..<25, boxHeights: [Double](repeating: 120, count: bottomY.count),
            fps: 59.684)
        XCTAssertEqual(landing.map { 148 + $0 }, 179)
    }

    /// A jump to the left whose box bottom stops at 90, with one foot down four frames before that: the
    /// landing is that foot's when it is the board-side one (the same synthetic jump as the server's
    /// tests/test_longjump_analysis.py).
    func testLandingIsTheBoardSideFootOnlyWhenItIsDownFirst() {
        func landing(
            firstFootDx: Double, framesEarlier: Int, toTheRight: Bool = false, crossAt: Int = 0,
            stillFalling: Set<String> = []
        ) -> Int {
            let bottomY = (0..<150).map { frame -> Double in
                if frame >= 50 && frame <= 70 { return 700 - 5 * Double(frame - 50) }
                if frame > 70 && frame <= 90 { return 600 + 5 * Double(frame - 70) }
                return 700
            }
            let ground = bottomY[90 - framesEarlier]
            let joints = ["hip", "heel", "big_toe", "small_toe"]
            let names = ["left", "right"].flatMap { side in joints.map { "\(side)_\($0)" } }
            let points = bottomY.enumerated().map { frame, y -> [SIMD2<Double>] in
                let hipX = 1500 - 5 * Double(frame)
                let firstY = frame > 70 ? min(y, ground) : y
                let dx = frame < crossAt ? -firstFootDx : firstFootDx
                return [(dx, firstY), (-dx, y)].flatMap { dx, footY in
                    joints.map { joint -> SIMD2<Double> in
                        let x = joint == "hip" ? hipX : hipX + dx
                        let jointY = joint == "hip" ? 600 : stillFalling.contains(joint) ? y : footY
                        return SIMD2(toTheRight ? 3000 - x : x, jointY)
                    }
                }
            }
            let track = PoseTrack(
                frames: Array(0..<150), timestamps: (0..<150).map { Double($0) / 60 }, jointsXY: points,
                jointScores: Array(repeating: Array(repeating: 1, count: names.count), count: 150),
                jointIndex: Dictionary(uniqueKeysWithValues: zip(names, names.indices)),
                boxes: bottomY.map { SIMD4(950, $0 - 100, 1050, $0) })
            return JumpEventDetection.boardSideFootLanding(track, landing: 91, flight: 53..<87)
        }
        XCTAssertEqual(landing(firstFootDx: 20, framesEarlier: 4), 86)
        XCTAssertEqual(landing(firstFootDx: 20, framesEarlier: 0), 91)
        XCTAssertEqual(landing(firstFootDx: -20, framesEarlier: 4), 91)
        XCTAssertEqual(landing(firstFootDx: 20, framesEarlier: 4, toTheRight: true), 86)
        // The feet cross just before the landing: the foot nearer the board at the landing counts.
        XCTAssertEqual(landing(firstFootDx: 20, framesEarlier: 4, crossAt: 90), 86)
        // Both the heel and the toes have to be down.
        XCTAssertEqual(landing(firstFootDx: 20, framesEarlier: 4, stillFalling: ["heel"]), 91)
        XCTAssertEqual(landing(firstFootDx: 20, framesEarlier: 4, stillFalling: ["big_toe", "small_toe"]), 91)
        // At most 0.1 s back.
        XCTAssertEqual(landing(firstFootDx: 20, framesEarlier: 12), 85)
    }

    func testBoardContactFromSpeed() throws {
        try replay("_support_run_from_speed") { c, call in
            checkBoardRule(try call.arg("rule"), c.name)
            let got = JumpEventDetection.supportRunFromSpeed(
                try call.arg("speed").doubles, flightStart: try XCTUnwrap(call.arg("flight_start").intValue),
                threshold: try XCTUnwrap(call.arg("threshold").fixtureDouble), rule: BoardContactRule())
            let expected = call.result.ints
            XCTAssertEqual(got.map { [$0.start, $0.end] } ?? [], expected, c.name)
        }
        try replay("_adaptive_board_contact_from_speed") { c, call in
            checkBoardRule(try call.arg("rule"), c.name)
            let got = JumpEventDetection.adaptiveBoardContactFromSpeed(
                try call.arg("speed").doubles, flightStart: try XCTUnwrap(call.arg("flight_start").intValue),
                rule: BoardContactRule())
            XCTAssertEqual(got, call.result.intValue, c.name)
        }
        try replay("_select_board_contact_from_speed") { c, call in
            checkBoardRule(try call.arg("rule"), c.name)
            let scale = try call.arg("scale_speed")
            let got = JumpEventDetection.selectBoardContactFromSpeed(
                try call.arg("speed").doubles, flightStart: try XCTUnwrap(call.arg("flight_start").intValue),
                scaleSpeed: scale.isNull ? nil : scale.doubles)
            XCTAssertEqual(got.index, call.result["index"]?.intValue, c.name)
            XCTAssertEqual(got.mode, call.result["mode"]?.stringValue, c.name)
            XCTAssertEqual(got.referenceSpeed?.bitPattern, call.result["reference_speed"]?.fixtureDouble?.bitPattern, c.name)
            XCTAssertEqual(
                got.precontactBelowFixedFraction?.bitPattern,
                call.result["precontact_below_fixed_fraction"]?.fixtureDouble?.bitPattern, c.name)
        }
    }

    func testBoardContactAndToeOff() throws {
        try replay("find_board_contact") { c, call in
            checkBoardRule(try call.arg("rule"), c.name)
            let got = JumpEventDetection.findBoardContact(
                try c.track(call.arg("track")), flightStart: try XCTUnwrap(call.arg("flight_start").intValue))
            XCTAssertEqual(got, call.result.intValue, c.name)
        }
        try replay("find_toe_off") { c, call in
            checkBoardRule(try call.arg("rule"), c.name)
            let got = JumpEventDetection.findToeOff(
                try c.track(call.arg("track")), boardContact: try call.arg("board_contact").intValue,
                flightStart: try call.arg("flight_start").intValue)
            XCTAssertEqual(got, call.result.intValue, c.name)
        }
    }
}
