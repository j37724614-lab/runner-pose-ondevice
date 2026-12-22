import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// A loaded model kept from one analysis to the next.
///
/// Loading Core ML models onto the Neural Engine is slow once the system's own cache has gone
/// cold: on iPad (3) the 2D stage spent 3.7-4.4 s getting its models ready when the previous
/// analysis was ten minutes or more earlier, 0.5 s when it was a minute and a half earlier.
/// `value(for:load:)` returns the kept value when `key` names the same models, and otherwise
/// drops it and loads anew; a memory warning drops it too, so the next analysis loads again.
///
/// Analyses run one at a time (the plugin refuses a second while one runs); two concurrent
/// first calls would each load.
actor KeptModel<Value: Sendable> {
    private var kept: (key: String, value: Value)?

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

    /// The value for `key`, and whether it was kept from an earlier call.
    func value(
        for key: String,
        load: @Sendable () async throws -> Value
    ) async throws -> (value: Value, reused: Bool) {
        if let kept, kept.key == key {
            return (kept.value, true)
        }
        kept = nil  // let the old models go before the new ones load
        let value = try await load()
        kept = (key, value)
        return (value, false)
    }

    func release() {
        kept = nil
    }
}
