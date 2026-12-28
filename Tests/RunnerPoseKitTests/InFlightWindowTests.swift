import Foundation
import XCTest
@testable import RunnerPoseKit

/// The bounded window behind the pipelined frame loop (規劃書 §04 管線並行): results in submission
/// order whatever order the jobs finish in, at most `capacity` jobs left running behind the caller,
/// capacity 0 as plain sequential execution, a failing job cancelling the ones behind it, and no
/// job outliving the window when the caller stops early.
final class InFlightWindowTests: XCTestCase {
    func testResultsComeBackInSubmissionOrderWhenLaterJobsFinishFirst() async throws {
        let window = InFlightWindow<Int, Int>(capacity: 2)
        var seen: [Int] = []
        for index in 0..<8 {
            // Each job finishes before the one submitted ahead of it.
            let delay = UInt64(8 - index) * 5_000_000
            if let (ticket, value) = try await window.submit(index, {
                try await Task.sleep(nanoseconds: delay)
                return index * 10
            }) {
                XCTAssertEqual(value, ticket * 10)
                seen.append(ticket)
            }
        }
        for (ticket, value) in try await window.drain() {
            XCTAssertEqual(value, ticket * 10)
            seen.append(ticket)
        }
        XCTAssertEqual(seen, Array(0..<8))
        XCTAssertEqual(window.count, 0)
    }

    func testAtMostCapacityJobsRunBehindTheCaller() async throws {
        for capacity in [0, 1, 2, 4] {
            let running = Running()
            let window = InFlightWindow<Int, Int>(capacity: capacity)
            for index in 0..<12 {
                _ = try await window.submit(index, {
                    await running.enter()
                    try await Task.sleep(nanoseconds: 3_000_000)
                    await running.leave()
                    return index
                })
                XCTAssertLessThanOrEqual(window.count, capacity)
            }
            _ = try await window.drain()
            let peak = await running.peak
            XCTAssertLessThanOrEqual(peak, capacity + 1, "capacity \(capacity)")
        }
    }

    func testCapacityZeroHandsEachJobBackOnSubmit() async throws {
        let window = InFlightWindow<Int, Int>(capacity: 0)
        for index in 0..<5 {
            let finished = try await window.submit(index, { index })
            XCTAssertEqual(finished?.ticket, index)
        }
        let rest = try await window.drain()
        XCTAssertTrue(rest.isEmpty)
    }

    func testSubmitDoesNotWaitWhileWithinCapacity() async throws {
        let gate = Gate()
        let window = InFlightWindow<Int, Int>(capacity: 2)
        // Both jobs are blocked on the gate; were submit waiting for them, this would never return.
        let first = try await window.submit(0, { await gate.wait(); return 0 })
        let second = try await window.submit(1, { await gate.wait(); return 1 })
        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(window.count, 2)
        await gate.open()
        let finished = try await window.drain()
        XCTAssertEqual(finished.map(\.ticket), [0, 1])
    }

    func testFailingJobRethrowsAndCancelsTheJobsBehindIt() async throws {
        struct Failure: Error {}
        let cancelled = Running()
        let window = InFlightWindow<Int, Int>(capacity: 2)
        let slowJob: @Sendable () async throws -> Int = {
            do {
                try await Task.sleep(nanoseconds: 5_000_000_000)
            } catch is CancellationError {
                await cancelled.enter()
                throw CancellationError()
            }
            return 0
        }
        _ = try await window.submit(0, {
            try await Task.sleep(nanoseconds: 5_000_000)
            throw Failure()
        })
        _ = try await window.submit(1, slowJob)
        do {
            // A third job overfills the window, so submit waits for the first, which fails.
            _ = try await window.submit(2, slowJob)
            XCTFail("the failing job's error should come out of submit")
        } catch is Failure {
        }
        XCTAssertEqual(window.count, 0)
        // The window waited for them before rethrowing, so no job outlives it.
        let cancelledJobs = await cancelled.now
        XCTAssertEqual(cancelledJobs, 2, "both jobs behind the failure are cancelled and ended")
    }

    /// The last frames of a video: the ones before a failure come back at every capacity.
    func testJobsFinishedBeforeAFailureAreHandedBackAtEveryCapacity() async throws {
        struct Failure: Error {}
        for capacity in [0, 1, 2, 4] {
            let window = InFlightWindow<Int, Int>(capacity: capacity)
            var seen: [Int] = []
            do {
                for index in 0..<4 {
                    if let finished = try await window.submit(index, {
                        if index == 3 { throw Failure() }
                        return index
                    }) { seen.append(finished.ticket) }
                }
                while let finished = try await window.next() { seen.append(finished.ticket) }
                XCTFail("the failing job's error should come out")
            } catch is Failure {
            }
            XCTAssertEqual(seen, [0, 1, 2], "capacity \(capacity)")
        }
    }

    func testSettleWaitsForEveryJobAndKeepsThoseBeforeTheFirstFailure() async throws {
        struct Failure: Error {}
        let gate = Gate()
        let ended = Running()
        let window = InFlightWindow<Int, Int>(capacity: 4)
        for index in 0..<4 {
            _ = try await window.submit(index, {
                await gate.wait()
                // A job that ignores cancellation, like a Core ML prediction on a dispatch queue.
                try? await Task.sleep(nanoseconds: UInt64(4 - index) * 3_000_000)
                await ended.enter()
                if index == 2 { throw Failure() }
                return index
            })
        }
        await gate.open()
        let finished = await window.settle()
        XCTAssertEqual(finished.map(\.ticket), [0, 1], "jobs after the first failure are dropped")
        let endedJobs = await ended.now
        XCTAssertEqual(endedJobs, 4, "settle returns only after every job has ended")
        XCTAssertEqual(window.count, 0)
    }
}

private extension InFlightWindow {
    /// Every job still in the window, oldest first.
    func drain() async throws -> [Finished] {
        var finished: [Finished] = []
        while let oldest = try await next() { finished.append(oldest) }
        return finished
    }
}

/// Counts jobs running at once and the most seen.
private actor Running {
    private(set) var now = 0
    private(set) var peak = 0

    func enter() {
        now += 1
        peak = max(peak, now)
    }

    func leave() {
        now -= 1
    }
}

/// Holds jobs until opened.
private actor Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
