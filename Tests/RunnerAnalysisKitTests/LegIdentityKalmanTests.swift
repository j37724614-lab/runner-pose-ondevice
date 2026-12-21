import Foundation
import XCTest
@testable import RunnerAnalysisKit

/// LegIdentityKalman against Server's core/steps/leg_identity_kalman.py on the same inputs
/// (scripts/parity/dump_leg_identity_kalman_fixture.py): synthetic runners, the pipeline's i17
/// Mix B fixture and Local's own Mix B 2D of sessions 37d03be0 and fc3e06f7.
final class LegIdentityKalmanTests: XCTestCase {
    func testDecoderMakesServersDecisionOnEveryFrame() throws {
        for fixture in try Self.cases() {
            let (keypoints, boxes) = fixture.inputs
            XCTAssertEqual(
                LegIdentityKalman.decodable(keypoints, boxes: boxes, width: fixture.width, height: fixture.height),
                fixture.decodable, fixture.name
            )
            let fix = LegIdentityKalman.swapfix(keypoints, boxes: boxes, width: fixture.width, height: fixture.height)
            XCTAssertEqual(fix.state, fixture.state, fixture.name)
            XCTAssertEqual(fix.unknown.map { $0 ? 1 : 0 }, fixture.unknown, fixture.name)
            for (value, expected) in zip(fix.noiseR + fix.noiseQ, fixture.noiseR + fixture.noiseQ) {
                XCTAssertEqual(value, expected ?? .nan, accuracy: 1e-9 * max(1, abs(expected ?? 0)), fixture.name)
            }
            for (value, expected) in zip(fix.pChosen, fixture.pChosen) {
                XCTAssertEqual(value, expected ?? .nan, accuracy: 1e-6, fixture.name)
            }
            let observed = keypoints.map { $0[11].x.isFinite }
            let checked = LegIdentityKalman.rejectAsymmetricSwaps(
                keypoints, state: fix.state, unknown: zip(fix.unknown, observed).map { $0 || !$1 }
            )
            XCTAssertEqual(checked.state, fixture.checkedState, fixture.name)
            XCTAssertEqual(checked.rejected, fixture.rejected, fixture.name)
        }
    }

    /// Session 37d03be0: Mix B put the planted foot on the left and the airborne foot on the right
    /// at frames 26 and 27, just before the first touchdown. Later stages get them swapped back;
    /// the frames around them, and the report, say so.
    func testMixBSwapBeforeTheFirstTouchdownIsSwappedBack() throws {
        let fixture = try XCTUnwrap(try Self.cases().first { $0.name == "ipad_37d03be0" })
        let (keypoints, boxes) = fixture.inputs
        let frames = keypoints.enumerated().map { offset, joints -> Pose2DFrame in
            let observed = joints[11].x.isFinite
            return Pose2DFrame(
                cameraIndex: 0,
                sourceFrame: 22 + offset,
                timestampSeconds: Double(22 + offset) / 24,
                bbox: Pose2DBoundingBox(x1: boxes[offset].x1, y1: boxes[offset].y1, x2: boxes[offset].x2, y2: boxes[offset].y2),
                joints: observed ? joints.enumerated().map { Pose2DJoint(x: $1.x, y: $1.y, score: Double($0) / 100) } : [],
                valid: observed,
                bboxExtrapolated: !observed
            )
        }
        let request = AnalysisRequest(
            analysisKind: .running,
            cameras: [AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "/tmp/37d03be0.mp4", sha256: String(repeating: "d", count: 64),
                    fps: 24, width: 1280, height: 720, frameCount: 173, rotationDegrees: 0
                )
            )]
        )
        let input = Analysis2DResult(frames: frames, durationSeconds: 1, legIdentityDPEnabled: false, legIdentityKalmanEnabled: true)

        let result = LegIdentityKalman.corrected(input, request: request)

        for (before, after) in zip(input.frames, result.frames) {
            let swapped = [26, 27].contains(before.sourceFrame)
            guard !before.joints.isEmpty else { continue }
            for (left, right) in [(15, 16), (17, 20), (18, 21), (19, 22)] {
                XCTAssertEqual(after.joints[left], swapped ? before.joints[right] : before.joints[left], "frame \(before.sourceFrame)")
            }
            XCTAssertEqual(after.joints[13], before.joints[13], "the knees stay (lower leg only)")
        }
        let rows = String(decoding: try XCTUnwrap(result.legIdentityKalmanCSV), as: UTF8.self)
            .split(separator: "\n").dropFirst().map { $0.split(separator: ",", omittingEmptySubsequences: false) }
        XCTAssertEqual(rows.count, 79)
        XCTAssertEqual(rows.filter { $0[3] != "0" }.map { String($0[1]) + ":" + String($0[4]) }, ["26:lower_leg_only", "27:lower_leg_only"])
        XCTAssertEqual(rows.first { $0[1] == "86" }?[6], "1", "the bridged frame has no joints: unobserved")

        var off = input
        off.legIdentityKalmanEnabled = false
        XCTAssertEqual(LegIdentityKalman.corrected(off, request: request), off)
    }

    // MARK: Fixture

    struct Case: Decodable {
        var name: String
        var width: Double
        var height: Double
        var keypoints: [[Double?]]
        var boxes: [[Double?]]
        var decodable: Bool
        var state: [Int]
        var unknown: [Int]
        var noiseR: [Double?]
        var noiseQ: [Double?]
        var pChosen: [Double?]
        var checkedState: [Int]
        var rejected: [Int]

        enum CodingKeys: String, CodingKey {
            case name, width, height, keypoints, boxes, decodable, state, unknown, rejected
            case noiseR = "noise_r", noiseQ = "noise_q", pChosen = "p_chosen", checkedState = "checked_state"
        }

        var inputs: ([[LegIdentityKalman.Point]], [LegIdentityKalman.Box]) {
            let points = keypoints.map { flat in
                stride(from: 0, to: flat.count, by: 2).map {
                    LegIdentityKalman.Point(x: flat[$0] ?? .nan, y: flat[$0 + 1] ?? .nan)
                }
            }
            let boxes = boxes.map { LegIdentityKalman.Box(x1: $0[0]!, y1: $0[1]!, x2: $0[2]!, y2: $0[3]!) }
            return (points, boxes)
        }
    }

    static func cases() throws -> [Case] {
        struct File: Decodable { var cases: [Case] }
        let url = try XCTUnwrap(Bundle.module.url(
            forResource: "cases",
            withExtension: "json",
            subdirectory: "Fixtures/leg_identity_kalman"
        ))
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: url)).cases
    }
}
