import XCTest
@testable import LongJumpKit

/// BoardDetector replaying every recorded server call (testdata/longjump/*/calls.json).
final class BoardDetectorTests: XCTestCase {
    private func boardRule(_ v: JSONValue?) -> BoardRule {
        var rule = BoardRule()
        guard let v, !v.isNull else { return rule }
        rule.ringPx = v["ring_px"]!.intValue!
        rule.minArea = v["min_area"]!.intValue!
        rule.maxArea = v["max_area"]!.intValue!
        rule.minRingRed = v["min_ring_red"]!.doubleValue!
        XCTAssertEqual(v["search_margin"]!.doubleValue!, rule.searchMargin)
        return rule
    }

    private func contactRule(_ v: JSONValue?) -> BoardContactRule {
        var rule = BoardContactRule()
        guard let v, !v.isNull else { return rule }
        rule.maxStillSpeedPerS = v["max_still_speed_per_s"]!.doubleValue!
        rule.toeOffMaxStillSpeedPerS = v["toe_off_max_still_speed_per_s"]!.doubleValue!
        rule.maxBridgeFrames = v["max_bridge_frames"]!.intValue!
        rule.speedSmoothing = v["speed_smoothing"]!.intValue!
        rule.boardDistanceRatio = v["board_distance_ratio"]!.doubleValue!
        rule.maxGapBeforeFlight = v["max_gap_before_flight"]!.intValue!
        rule.maxFramesBack = v["max_frames_back"]!.intValue!
        rule.adaptiveTdRatio = v["adaptive_td_ratio"]!.doubleValue!
        rule.adaptiveTdMaxDisagreementFrames = v["adaptive_td_max_disagreement_frames"]!.intValue!
        rule.adaptiveValleyLookbackFrames = v["adaptive_valley_lookback_frames"]!.intValue!
        rule.adaptiveReferenceLookbackFrames = v["adaptive_reference_lookback_frames"]!.intValue!
        rule.adaptiveReferencePercentile = v["adaptive_reference_percentile"]!.doubleValue!
        rule.adaptiveFloorSamples = v["adaptive_floor_samples"]!.intValue!
        rule.fixedTdMinReferenceRatio = v["fixed_td_min_reference_ratio"]!.doubleValue!
        rule.fixedTdMaxPrecontactBelowFraction = v["fixed_td_max_precontact_below_fraction"]!.doubleValue!
        return rule
    }

    private func checkMask(_ mask: BinaryMask, _ expected: JSONValue, _ label: String) {
        XCTAssertEqual(mask.count, expected["count"]?.intValue, "\(label) count")
        XCTAssertEqual(FNV1a64.rows(mask.data, rowLength: mask.width), expected["$hash"]?.stringValue, "\(label) hash")
    }

    /// The first frame, or the one with its colours corrected.
    private func image(_ call: RecordedCall, _ c: LongJumpCase) throws -> PixelImage {
        let first = try XCTUnwrap(try c.firstFrame(), c.name)
        return try call.arg("image")["$image"]?.stringValue == "first_frame" ? first : BoardDetector.grayWorld(first)
    }

    func testMasksAndDetectBoard() throws {
        var replayed: [String: Int] = [:]
        for c in try LongJumpCase.all() {
            for call in try c.calls() {
                switch call.name {
                case "red_runway_mask":
                    checkMask(BoardDetector.redRunwayMask(try image(call, c)), call.result, "\(c.name) red")
                case "white_mask":
                    checkMask(BoardDetector.whiteMask(try image(call, c)), call.result, "\(c.name) white")
                case "gray_world":
                    let corrected = BoardDetector.grayWorld(try image(call, c))
                    XCTAssertEqual(
                        FNV1a64.rows(corrected.data, rowLength: corrected.width * 3),
                        call.result["$hash"]?.stringValue, "\(c.name) gray_world")
                case "detect_board_color_corrected":
                    let mask = BoardDetector.detectBoardColorCorrected(
                        try image(call, c), pitAnchors: try call.arg("pit_anchors").arrayValue!.map(\.point2),
                        pitSide: try XCTUnwrap(call.arg("pit_side").side))
                    XCTAssertEqual(mask, call.result.mask, "\(c.name) corrected board")
                case "confirmed_board":
                    let board = BoardDetector.confirmedBoard(
                        try image(call, c), ConfirmedTakeoffLine(fixture: try call.arg("selection")),
                        pitSide: try XCTUnwrap(call.arg("pit_side").side))
                    XCTAssertEqual(board, BoardView(fixture: call.result), "\(c.name) confirmed board")
                case "detect_board":
                    let result = BoardDetector.detectBoard(
                        try image(call, c), rule: boardRule(call.args["rule"]),
                        confirmedLine: call.args["confirmed_line"].flatMap(TakeoffLine.init(fixture:)),
                        pitSide: try XCTUnwrap(call.arg("pit_side").side))
                    let expected = call.result["candidates"]!.arrayValue!
                    XCTAssertEqual(result.candidates.count, expected.count, "\(c.name) candidates")
                    for (a, e) in zip(result.candidates, expected) {
                        XCTAssertEqual(a.ringRed.bitPattern, e["ring_red"]!.doubleValue!.bitPattern, "\(c.name) ring_red")
                        XCTAssertEqual(a.area, e["area"]!.intValue)
                        XCTAssertEqual(a.label, e["label"]!.intValue)
                        XCTAssertEqual(a.bbox, e["bbox"]!.ints)
                    }
                    XCTAssertEqual(result.mask, call.result["mask"]?.mask, "\(c.name) mask")
                default: continue
                }
                replayed[call.name, default: 0] += 1
            }
        }
        print("replayed \(replayed)")
        XCTAssertEqual(replayed.count, 6, "every kind of call was replayed")
    }

    func testFitTakeoffLine() throws {
        var n = 0
        for c in try LongJumpCase.all() {
            for call in try c.calls("fit_takeoff_line") {
                let mask = try XCTUnwrap(call.args["board_mask"]?.mask)
                let side = try XCTUnwrap(call.args["pit_side"]?.side)
                let line = BoardDetector.fitTakeoffLine(mask, pitSide: side)
                let expected = try XCTUnwrap(TakeoffLine(fixture: call.result))
                XCTAssertEqual(line, expected, c.name)
                n += 1
            }
        }
        print("replayed fit_takeoff_line \(n)")
        XCTAssertGreaterThan(n, 0)
    }

    func testBoardRowWidth() throws {
        var n = 0
        for c in try LongJumpCase.all() {
            for call in try c.calls("board_row_width_px") {
                let mask = try XCTUnwrap(call.args["board_mask"]?.mask)
                let width = BoardDetector.boardRowWidthPx(mask)
                XCTAssertEqual(width, call.result.doubleValue, c.name)
                n += 1
            }
        }
        print("replayed board_row_width_px \(n)")
        XCTAssertGreaterThan(n, 0)
    }

    func testFindBoardContactWithBoard() throws {
        var n = 0
        for c in try LongJumpCase.all() {
            for call in try c.calls("find_board_contact_with_board") {
                let track = try c.track(call.arg("track"))
                let mask = call.args["board_mask"]?.mask
                let line = call.args["takeoff_line"].flatMap { TakeoffLine(fixture: $0) }
                let side = call.args["pit_side"]?.side ?? .left
                let result = BoardDetector.findBoardContactWithBoard(
                    track: track, flightStart: try XCTUnwrap(call.arg("flight_start").intValue),
                    boardMask: mask, takeoffLine: line, pitSide: side, rule: contactRule(call.args["rule"])
                )
                let expected = try XCTUnwrap(BoardContactAssessment(fixture: call.result))
                XCTAssertEqual(result, expected, c.name)
                n += 1
            }
        }
        print("replayed find_board_contact_with_board \(n)")
        XCTAssertGreaterThan(n, 0)
    }

    /// Release-mode timing of detect_board on a 4K frame (printed; run with -c release).
    func testDetectBoardTiming() throws {
        guard let c = try LongJumpCase.all().first(where: { $0.name.hasPrefix("gt_") }),
              let image = try c.firstFrame() else { throw XCTSkip("no 4K frame") }
        let start = Date()
        let runs = 3
        for _ in 0..<runs { _ = BoardDetector.detectBoard(image) }
        print("detect_board \(image.width)x\(image.height): \(Date().timeIntervalSince(start) / Double(runs) * 1000) ms")
    }
}
