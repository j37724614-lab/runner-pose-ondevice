import XCTest
@testable import RunnerAnalysisKit

/// Server's step analysis on Server's own inputs, from its running sessions
/// (scripts/parity/dump_step_analysis_fixture.py): the same touchdowns, feet, contact points,
/// world positions and step lengths.
final class ServerStepAnalysisTests: XCTestCase {
    func testStepsMatchServerOnItsSessions() throws {
        let cases = try Self.loadCases()
        XCTAssertFalse(cases.isEmpty)
        for fixture in cases {
            let result = ServerStepAnalysis.analyze(
                rows: fixture.rows, footContacts: fixture.footContacts, cameras: fixture.cameras,
                distanceM: fixture.distanceM, fps: fixture.fps
            )
            let name = fixture.name
            XCTAssertEqual(result.events.map(\.seqFrame), fixture.events.map { $0.int("seq_frame") }, "\(name) touchdowns")
            XCTAssertEqual(result.rejected.map(\.seqFrame), fixture.rejected.map { $0.int("seq_frame") }, "\(name) rejected")
            for (mine, theirs) in zip(result.events + result.rejected, fixture.events + fixture.rejected) {
                let at = "\(name) seq \(mine.seqFrame)"
                XCTAssertEqual(mine.foot.rawValue, theirs.string("foot"), "\(at) foot")
                XCTAssertEqual(mine.contactJoint, theirs.string("contact_joint"), "\(at) joint")
                XCTAssertEqual(mine.contactValid, theirs.bool("contact_valid"), "\(at) valid")
                XCTAssertEqual(mine.contactSelectionReason, theirs.string("contact_selection_reason"), "\(at) selection")
                XCTAssertEqual(mine.contactRejectionReason, theirs.string("contact_rejection_reason"), "\(at) rejection")
                Self.assertClose(mine.contactX, theirs.double("contact_x"), "\(at) contact x")
                Self.assertClose(mine.contactY, theirs.double("contact_y"), "\(at) contact y")
                Self.assertClose(mine.worldX, theirs.double("world_x_m"), "\(at) world x")
                Self.assertClose(mine.worldY, theirs.double("world_y_m"), "\(at) world y")
                Self.assertClose(mine.stepLengthM, theirs.double("step_length_m"), "\(at) step length")
                XCTAssertEqual(mine.homographyLateralValid, theirs.bool("homography_lateral_valid"), "\(at) lateral")
                XCTAssertEqual(mine.homographyYInterpolated, theirs.bool("homography_y_interpolated"), "\(at) interpolated")
            }
            Self.assertClose(result.averageStepLengthM, fixture.averageStepLengthM, "\(name) mean step")
            Self.assertClose(result.averageCadenceSPM, fixture.averageCadenceSPM, "\(name) cadence")
        }
    }

    func testTouchdownsAndFeetMatchServerBeforeContactSelection() throws {
        for fixture in try Self.loadCases() {
            let calibrations = ServerStepAnalysis.sequentialCalibrations(fixture.cameras, distanceM: fixture.distanceM)
            var detected: [ServerStepAnalysis.Event] = []
            for camera in Set(fixture.rows.map(\.cam)).sorted() {
                let next = fixture.rows.filter { $0.cam == camera + 1 }
                let previous = fixture.rows.filter { $0.cam == camera - 1 }
                detected += ServerStepAnalysis.detectSteps(
                    fixture.rows.filter { $0.cam == camera }, calibration: calibrations[camera],
                    fps: ServerStepAnalysis.fpsFor(fixture.fps, camera),
                    lookahead: Array(next.prefix(20)), lookbehind: Array(previous.suffix(20))
                )
            }
            detected = ServerStepAnalysis.inheritFootLabelsAcrossCameras(detected)
            XCTAssertEqual(detected.map(\.seqFrame), fixture.detected.map { $0.int("seq_frame") }, fixture.name)
            XCTAssertEqual(detected.map(\.foot.rawValue), fixture.detected.map { $0.string("foot") }, fixture.name)
        }
    }

    /// Session 37d03be0's six anchors as the app sends them (with the 20 m run as a distance),
    /// turned around: Server's camera, which has no distance, so steps are measured with the
    /// homography and not the start/end lines.
    func testLocalCalibrationBecomesServersCamera() throws {
        let fixture = try XCTUnwrap(Self.loadCases().first { $0.name == "37d03be0" })
        func p(_ x: Double, _ y: Double) -> AnalysisPoint { AnalysisPoint(x: x, y: y) }
        let image = [
            p(152.2919708029198, 415.7664233576642), p(1047.3576642335765, 429.7810218978102),
            p(1172.5547445255474, 450.3357664233577), p(3.7372262773722653, 440.99270072992704),
            p(627.499318938264, 423.2070394558168), p(631.3986017311606, 446.00997791181186),
        ]
        let request = AnalysisRequest(analysisKind: .running, cameras: [AnalysisCamera(
            cameraIndex: 0,
            video: AnalysisVideo(uri: "/tmp/37d03be0.mp4", sha256: String(repeating: "c", count: 64), fps: 24,
                                 width: 1280, height: 720, frameCount: 173, rotationDegrees: 0),
            calibration: AnalysisCalibration(
                startLine: [image[0], image[3]], endLine: [image[1], image[2]], distanceM: 20,
                homographyImagePoints: image,
                homographyWorldPointsM: [p(0, 0), p(20, 0), p(20, 2.64), p(0, 2.64), p(10, 0), p(10, 2.64)]
            )
        )]).turningAround(cameraIndices: [0])

        let camera = ServerAlignedGaitProcessor.serverCamera(request.cameras[0].calibration)

        let server = fixture.cameras[0]
        for (mine, theirs) in [
            (camera.homographySource, server.homographySource), (camera.homographyWorld, server.homographyWorld),
            (camera.startLine, server.startLine), (camera.endLine, server.endLine),
        ] {
            let mine = try XCTUnwrap(mine), theirs = try XCTUnwrap(theirs)
            XCTAssertEqual(mine.count, theirs.count)
            for (a, b) in zip(mine, theirs) {
                XCTAssertEqual(a.x, b.x, accuracy: 1e-9)
                XCTAssertEqual(a.y, b.y, accuracy: 1e-9)
            }
        }
        XCTAssertNil(camera.distanceM)
        XCTAssertEqual(ServerStepAnalysis.makeCalibration(camera, distanceM: nil).mode, .homography)
    }

    func testFilterAndPeaksMatchScipy() {
        // scipy.signal.butter(4, 6 / 12): b, a.
        let (b, a) = ButterworthLowPass.coefficients(order: 4, normalizedCutoff: 0.5)
        let scipyB = [0.09398085143379444, 0.37592340573517774, 0.5638851086027666, 0.37592340573517774, 0.09398085143379444]
        let scipyA = [1.0, -2.498001805406602e-16, 0.4860288220682695, -6.63518679012922e-17, 0.017664800872441898]
        for (mine, theirs) in zip(b + a, scipyB + scipyA) { XCTAssertEqual(mine, theirs, accuracy: 1e-12) }
        // find_peaks([0, 2, 1, 3, 3, 1, 0, 5, 0], distance=2, prominence=1.5): [3, 7], the plateau at its middle.
        let peaks = PeakFinder.findPeaks([0, 2, 1, 3, 3, 1, 0, 5, 0], distance: 2, prominence: 1.5)
        XCTAssertEqual(peaks.map(\.index), [3, 7])
        XCTAssertEqual(peaks.map(\.prominence), [3, 5])
    }

    // MARK: Fixture

    struct Case {
        var name: String
        var rows: [ServerStepAnalysis.AnkleRow]
        var footContacts: [Int: ServerStepAnalysis.FootContacts]
        var cameras: [ServerStepAnalysis.Camera]
        var distanceM: Double?
        var fps: [Double]
        var detected: [[String: Any]]
        var events: [[String: Any]]
        var rejected: [[String: Any]]
        var averageStepLengthM: Double?
        var averageCadenceSPM: Double?
    }

    static func loadCases() throws -> [Case] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "cases", withExtension: "json", subdirectory: "Fixtures/step_analysis"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let cases = try XCTUnwrap(root["cases"] as? [[String: Any]])
        return cases.map { raw in
            let rows = (raw["ankle_rows"] as! [[String: Any]]).map { row in
                ServerStepAnalysis.AnkleRow(
                    seqFrame: row.int("seq_frame"), origFrame: row.int("orig_frame"),
                    timeS: row.double("time_s")!, seqTimeS: row.double("seq_time_s")!, cam: row.int("cam"),
                    left: .init(x: row.double("left_ankle_x") ?? .nan, y: row.double("left_ankle_y") ?? .nan, conf: row.double("left_ankle_conf") ?? .nan),
                    right: .init(x: row.double("right_ankle_x") ?? .nan, y: row.double("right_ankle_y") ?? .nan, conf: row.double("right_ankle_conf") ?? .nan)
                )
            }
            var contacts: [Int: ServerStepAnalysis.FootContacts] = [:]
            for (seq, perSide) in raw["foot_contacts"] as! [String: [String: [String: [String: Any]]]] {
                var sides: ServerStepAnalysis.FootContacts = [:]
                for (side, joints) in perSide {
                    var points: [ServerStepAnalysis.FootJoint: ServerStepAnalysis.Point] = [:]
                    for (joint, point) in joints {
                        points[ServerStepAnalysis.FootJoint(rawValue: joint)!] = .init(
                            x: point.double("x") ?? .nan, y: point.double("y") ?? .nan, conf: point.double("conf") ?? .nan
                        )
                    }
                    sides[ServerStepAnalysis.Side(rawValue: side)!] = points
                }
                contacts[Int(seq)!] = sides
            }
            let cameras = (raw["cameras"] as! [[String: Any]]).map { camera in
                ServerStepAnalysis.Camera(
                    homographySource: points(camera["homography_src_points"]),
                    homographyWorld: points(camera["homography_dst_world"]),
                    startLine: points(camera["start_line"]), endLine: points(camera["end_line"]),
                    distanceM: camera.double("distance_m")
                )
            }
            return Case(
                name: raw["name"] as! String, rows: rows, footContacts: contacts, cameras: cameras,
                distanceM: raw.double("distance_m"), fps: (raw["fps"] as! [NSNumber]).map(\.doubleValue),
                detected: raw["detected"] as! [[String: Any]], events: raw["events"] as! [[String: Any]],
                rejected: raw["rejected"] as! [[String: Any]],
                averageStepLengthM: raw.double("average_step_length_m"), averageCadenceSPM: raw.double("average_cadence_spm")
            )
        }
    }

    static func points(_ value: Any?) -> [AnalysisPoint]? {
        guard let pairs = value as? [[NSNumber]] else { return nil }
        return pairs.map { AnalysisPoint(x: $0[0].doubleValue, y: $0[1].doubleValue) }
    }

    static func assertClose(_ mine: Double?, _ theirs: Double?, _ message: String, file: StaticString = #filePath, line: UInt = #line) {
        let mine = mine.flatMap { $0.isNaN ? nil : $0 }
        switch (mine, theirs) {
        case (nil, nil): return
        case let (a?, b?): XCTAssertEqual(a, b, accuracy: 1e-6, message, file: file, line: line)
        default: XCTFail("\(message): \(String(describing: mine)) vs \(String(describing: theirs))", file: file, line: line)
        }
    }
}

private extension Dictionary where Key == String, Value == Any {
    func int(_ key: String) -> Int { (self[key] as! NSNumber).intValue }
    func double(_ key: String) -> Double? { (self[key] as? NSNumber)?.doubleValue }
    func string(_ key: String) -> String { self[key] as? String ?? "" }
    func bool(_ key: String) -> Bool? { (self[key] as? NSNumber)?.boolValue }
}
