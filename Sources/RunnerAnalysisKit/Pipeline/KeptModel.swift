import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// A loaded model kept from one analysis to the next.
///
/// Loading Core ML models onto the Neural Engine is slow once the system's own cache has gone
/// cold: on iPad (3) the 2D stage spent 3.7-4.4 s getting its models ready when the previous
/// analysis was ten minutes or more earlier, 0.5 s when it was a minute and a half earlier.
/// `value(for:load:)` returns the kept value when `key` names the same models, waits for a load
/// of the same key already under way (the app's preload, say), and otherwise drops what it
/// kept and loads anew. A memory warning drops the value; the next call loads again.
actor KeptModel<Value: Sendable> {
    private var kept: (key: String, value: Value)?
    private var loading: (key: String, task: Task<Value, Error>)?

    init() {
        #if canImport(UIKit)
        // The store lives as long as the app, so the observer is never removed.
        _ = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            Task { await self?.release() }
        }
        #endif
    }

    /// The value for `key`, and whether an earlier call loaded it: kept from before, or loaded
    /// by a call that was still under way when this one came.
    func value(
        for key: String,
        load: @escaping @Sendable () async throws -> Value
    ) async throws -> (value: Value, reused: Bool) {
        if let kept, kept.key == key {
            return (kept.value, true)
        }
        if let loading, loading.key == key {
            return (try await loading.task.value, true)
        }
        kept = nil  // let the old models go before the new ones load
        let task = Task { try await load() }
        loading = (key, task)
        do {
            let value = try await task.value
            // Keep it unless a release or a load of other models came in the meantime.
            if loading?.task == task {
                loading = nil
                kept = (key, value)
            }
            return (value, false)
        } catch {
            if loading?.task == task { loading = nil }
            throw error
        }
    }

    func release() {
        kept = nil
        loading = nil
    }
}
