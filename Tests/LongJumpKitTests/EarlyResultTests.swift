import XCTest
@testable import LongJumpKit

/// The phone's own distance and foul against the server's early result on the same poses, outlines and
/// first frame: early.json of every recorded attempt with a pit.
final class EarlyResultTests: XCTestCase {

    func testEveryJumpMatchesTheServer() throws {
        let cases = try LongJumpCase.all(variants: true).filter { $0.pit != nil }
        var outcomes = [Result<Bool, Failure>](repeating: .success(false), count: cases.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: cases.count) { i in
            let outcome = Self.replay(cases[i])
            lock.lock()
            outcomes[i] = outcome
            lock.unlock()
        }
        var measured = 0
        for outcome in outcomes {
            switch outcome {
            case .success(let hasResult): measured += hasResult ? 1 : 0
            case .failure(let failure): XCTFail(failure.text)
            }
        }
        print("early results replayed: \(cases.count), with a result: \(measured)")
        XCTAssertGreaterThan(measured, 0)
    }

    private struct Failure: Error { var text: String }

    /// Whether the server had a result, which the phone's then equals.
    private static func replay(_ c: LongJumpCase) -> Result<Bool, Failure> {
        do {
            let early = try Fixtures.readJSON(c.folder.appendingPathComponent("early.json"))
            let result = EarlyResult.measure(
                poses: early["frames"]!.arrayValue!.map(GivenPose.init(fixture:)),
                jointOrder: early["joint_order"]!.arrayValue!.compactMap(\.stringValue),
                fps: early["fps"]!.doubleValue!, firstFrame: try c.firstFrame()!, pit: c.pit!,
                confirmedLine: c.confirmedLine, outlines: try c.outlines() ?? NoLanding())
            let differences = jsonDifferences(result.map(JSONValue.object) ?? .null, early["result"]!, tolerance: 1e-6)
            guard differences.isEmpty else {
                return .failure(.init(text: "\(c.name):\n" + differences.prefix(20).joined(separator: "\n")))
            }
            return .success(result != nil)
        } catch {
            return .failure(.init(text: "\(c.name): \(error)"))
        }
    }

    func testAFrameWithoutADetectionGetsABoxBetweenItsNeighbours() {
        func pose(_ frame: Int, _ box: SIMD4<Double>?, valid: Bool = true) -> GivenPose {
            GivenPose(frame: frame, box: box, joints: [SIMD2(1, 2)], scores: [1], valid: valid)
        }
        let track = EarlyResult.asTracked(
            [
                pose(3, nil), pose(4, SIMD4(10.9, 0, 50, 100.9)), pose(5, nil), pose(6, SIMD4(0, 0, 9, 39.9)),
                pose(7, SIMD4(13.2, 0, 53, 100), valid: false), pose(8, SIMD4(14, 0, 54, 100)), pose(9, nil),
            ],
            jointOrder: ["nose"], fps: 50)
        XCTAssertEqual(track.frames, [4, 5, 6, 8]) // 3 and 9 are outside the detections, 7 has no skeleton
        XCTAssertEqual(track.timestamps, [0.08, 0.1, 0.12, 0.16])
        XCTAssertEqual(track.boxes.map(\.x), [10, 11, 12, 14]) // 6 is too low to be the runner's
    }
}

/// An attempt without a landing has no outlines, and needs none.
private struct NoLanding: RunnerMaskSource {
    func covers(_ frames: ClosedRange<Int>) -> Bool { false }
    func runnerMask(frame: Int) -> RunnerMask? { nil }
}

extension GivenPose {
    init(fixture frame: JSONValue) {
        let joints = frame["joints"]!.arrayValue!
        let box = frame["bbox"].flatMap { box -> SIMD4<Double>? in
            guard !box.isNull, frame["bbox_extrapolated"]?.boolValue == false else { return nil }
            return SIMD4(["x1", "y1", "x2", "y2"].map { box[$0]!.doubleValue! })
        }
        self.init(
            frame: frame["source_frame"]!.intValue!, box: box,
            joints: joints.map { SIMD2($0["x"]?.fixtureDouble ?? .nan, $0["y"]?.fixtureDouble ?? .nan) },
            scores: joints.map { $0["score"]?.fixtureDouble ?? .nan }, valid: frame["valid"]!.boolValue!)
    }
}
