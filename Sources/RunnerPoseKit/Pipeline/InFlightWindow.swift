import Foundation

/// A bounded run of async jobs behind the caller, handed back in the order they were submitted
/// (規劃書 §04 管線並行: bounded depth, back-pressure).
///
/// `submit` starts a job and returns at once while at most `capacity` jobs are unfinished; past
/// that it waits for the oldest, which is the back-pressure that keeps the caller from running
/// ahead. Finished jobs come back oldest first, with the ticket they were submitted with, so the
/// caller sees them in submission order however the jobs interleave. Capacity 0 waits for every
/// job as soon as it is submitted: plain sequential execution.
///
/// No job outlives the window's use: if a job throws, the jobs behind it are cancelled and waited
/// for before the error is rethrown, and a caller that stops early for a reason of its own calls
/// `settle()`. Jobs that ignore cancellation (a Core ML prediction on a dispatch queue) therefore
/// always end before the caller moves on, so a model is never left running into the next use.
///
/// The same shape as Server's pose stream (runner-analysis-pipeline `core/pose_stream.py`): one
/// producer, a bounded FIFO with back-pressure, results in frame order.
final class InFlightWindow<Ticket, Value: Sendable> {
    typealias Finished = (ticket: Ticket, value: Value)

    let capacity: Int
    private var pending: [(ticket: Ticket, task: Task<Value, Error>)] = []

    init(capacity: Int) {
        self.capacity = max(0, capacity)
    }

    /// Jobs submitted and not yet handed back.
    var count: Int { pending.count }

    /// Start `work` for `ticket`. Returns the jobs that had to finish to bring the window back
    /// within `capacity`, oldest first; often none.
    func submit(_ ticket: Ticket, _ work: @escaping @Sendable () async throws -> Value) async throws -> [Finished] {
        pending.append((ticket, Task { try await work() }))
        var finished: [Finished] = []
        while pending.count > capacity {
            finished.append(try await takeOldest())
        }
        return finished
    }

    /// Wait for every job still running; all of them, oldest first.
    func drain() async throws -> [Finished] {
        var finished: [Finished] = []
        while !pending.isEmpty {
            finished.append(try await takeOldest())
        }
        return finished
    }

    /// For a caller stopping early: wait for every job still running, then hand back, oldest
    /// first, those that finished before the first one that failed. The rest are dropped.
    func settle() async -> [Finished] {
        var finished: [Finished] = []
        var failed = false
        while !pending.isEmpty {
            let oldest = pending.removeFirst()
            do {
                let value = try await oldest.task.value
                if !failed { finished.append((oldest.ticket, value)) }
            } catch {
                failed = true
            }
        }
        return finished
    }

    private func takeOldest() async throws -> Finished {
        let oldest = pending.removeFirst()
        do {
            return (oldest.ticket, try await oldest.task.value)
        } catch {
            for job in pending { job.task.cancel() }
            _ = await settle()
            throw error
        }
    }
}
