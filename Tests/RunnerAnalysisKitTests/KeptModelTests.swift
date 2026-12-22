import XCTest
@testable import RunnerAnalysisKit

final class KeptModelTests: XCTestCase {
    private actor LoadCounter {
        private(set) var count = 0
        func next() -> Int { count += 1; return count }
    }

    func testTheSameKeyReusesWhatTheFirstCallLoaded() async throws {
        let kept = KeptModel<Int>()
        let loads = LoadCounter()
        let first = try await kept.value(for: "mixb") { await loads.next() }
        let second = try await kept.value(for: "mixb") { await loads.next() }
        XCTAssertEqual(first.value, 1)
        XCTAssertFalse(first.reused)
        XCTAssertEqual(second.value, 1)
        XCTAssertTrue(second.reused)
        let count = await loads.count
        XCTAssertEqual(count, 1)
    }

    func testAnotherKeyLoadsAnewAndReleaseForgets() async throws {
        let kept = KeptModel<Int>()
        let loads = LoadCounter()
        _ = try await kept.value(for: "640") { await loads.next() }
        let other = try await kept.value(for: "1280") { await loads.next() }
        XCTAssertEqual(other.value, 2)
        XCTAssertFalse(other.reused)
        await kept.release()
        let afterRelease = try await kept.value(for: "1280") { await loads.next() }
        XCTAssertEqual(afterRelease.value, 3)
        XCTAssertFalse(afterRelease.reused)
    }

    func testAFailedLoadKeepsNothing() async throws {
        struct Failed: Error {}
        let kept = KeptModel<Int>()
        _ = try await kept.value(for: "mixb") { 1 }
        do {
            _ = try await kept.value(for: "hrnet") { throw Failed() }
            XCTFail("the load threw")
        } catch is Failed {}
        let again = try await kept.value(for: "mixb") { 2 }
        XCTAssertEqual(again.value, 2)
        XCTAssertFalse(again.reused)
    }
}
