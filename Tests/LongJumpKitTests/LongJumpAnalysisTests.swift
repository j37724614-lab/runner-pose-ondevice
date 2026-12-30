import XCTest
@testable import LongJumpKit

/// The whole analysis end to end against the server's analyse_long_jump on every recorded attempt:
/// same pose file, first frame, pit calibration, take-off line and runner's outlines.  The complete
/// result document, internal "_" keys included, must be identical.
final class LongJumpAnalysisTests: XCTestCase {

    func testWholeAnalysisMatchesTheServer() throws {
        let cases = try LongJumpCase.all(variants: true)
        var failures = [String?](repeating: nil, count: cases.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: cases.count) { i in
            let failure = Self.difference(cases[i])
            lock.lock()
            failures[i] = failure
            lock.unlock()
        }
        for failure in failures.compactMap({ $0 }) { XCTFail(failure) }
        print("analyse_long_jump replayed: \(cases.count), different: \(failures.compactMap { $0 }.count)")
    }

    /// What differs from the server's result; nil when nothing does.
    private static func difference(_ c: LongJumpCase) -> String? {
        do {
            let data = try Data(contentsOf: c.folder.appendingPathComponent("pose/keypoints_2d.json"))
            let result = LongJumpAnalysis.analyse(
                keypointsJSON: data, cameraIndex: c.cameraIndex, firstFrame: try c.firstFrame(),
                pit: c.pit, confirmedLine: c.confirmedLine, outlines: try c.outlines()
            )
            // 1e-6: every number but one matches exactly; the drawn line of a partly covered board is the
            // inverse of a 5-6 point homography, which only matches OpenCV to ~1e-9 relative.  Rounded
            // fields differ by >= 1e-4, so a rounding mistake still fails.
            let differences = jsonDifferences(.object(result), try c.result(), tolerance: 1e-6)
            return differences.isEmpty ? nil : "\(c.name):\n" + differences.prefix(20).joined(separator: "\n")
        } catch {
            return "\(c.name): \(error)"
        }
    }

    func testPublicResultDropsInternalKeys() throws {
        let c = try XCTUnwrap(LongJumpCase.all().first { $0.name.hasPrefix("session_") })
        let data = try Data(contentsOf: c.folder.appendingPathComponent("pose/keypoints_2d.json"))
        let result = LongJumpAnalysis.analyse(keypointsJSON: data, cameraIndex: c.cameraIndex, pit: c.pit)
        let clean = LongJumpAnalysis.publicResult(result)
        XCTAssertFalse(clean.keys.contains { $0.hasPrefix("_") })
        XCTAssertTrue(result.keys.contains("_landing_point"))
        // no first frame: no board check, no sand-mark search, the heel distance still stands
        XCTAssertNotNil(clean["distance"]?["official_m"]?.doubleValue)
    }

    func testTrackingLostWhenThePoseFileIsUnusable() {
        let result = LongJumpAnalysis.analyse(keypointsJSON: Data(#"{"frames": [], "joint_order": []}"#.utf8))
        XCTAssertEqual(result["status"], "tracking_lost")
        XCTAssertEqual(result["warnings"], ["pose: no valid pose frames"])
    }
}
