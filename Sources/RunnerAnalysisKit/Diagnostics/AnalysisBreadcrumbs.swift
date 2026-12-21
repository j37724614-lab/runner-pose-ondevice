import Foundation

/// The last steps of one analysis, each written and forced to disk before the
/// step runs. Core ML can `abort()` the whole app while loading a model; the
/// events already sent to Flutter, and Flutter's own log, may not survive that.
/// These lines do. Flutter's `AnalysisJournal` reads the last one when a run
/// started but never ended (`Documents/analysis_logs/native/<requestId>.log`).
///
/// Never throws and never stops an analysis: a line that cannot be written is
/// dropped.
public final class AnalysisBreadcrumbs: @unchecked Sendable {
    /// The trail of the analysis running in this task, bound by
    /// ``RunnerAnalysisEngine`` for the whole run, stages included.
    @TaskLocal public static var current: AnalysisBreadcrumbs?

    /// Writes `step` to the running analysis's trail, if it has one. For
    /// stages, which do not know where the trail lives.
    public static func mark(_ step: @autoclosure () -> String) {
        current?.mark(step())
    }

    private let handle: FileHandle?
    private let lock = NSLock()

    /// Appends to `fileURL`, creating it and its folder when missing.
    public init(fileURL: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        if !manager.fileExists(atPath: fileURL.path) {
            _ = manager.createFile(atPath: fileURL.path, contents: nil)
        }
        handle = try? FileHandle(forWritingTo: fileURL)
    }

    deinit {
        try? handle?.close()
    }

    /// Appends one timestamped line and waits until it is on disk.
    public func mark(_ step: String) {
        guard let handle else { return }
        let text = step.replacingOccurrences(of: "\n", with: " ")
        let line = Data("\(Self.formatter.string(from: Date())) \(text)\n".utf8)
        lock.lock()
        defer { lock.unlock() }
        do {
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: line)
            try handle.synchronize()
        } catch {
            // Dropped: see the type's documentation.
        }
    }

    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return formatter
    }()
}
