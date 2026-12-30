import Foundation
import RunnerPoseKit

/// Finds the runner's outline in some frames of a video. A protocol so that the engine's tests need no
/// Core ML model.
public protocol RunnerOutlining: Sendable {
    func outlines(in video: URL, looks: [RunnerSegmenter.Look]) async throws -> RunnerOutlines
}

/// ``RunnerSegmenter``, its model kept from one analysis to the next.
public struct KeptRunnerSegmenter: RunnerOutlining {
    private static let kept = KeptModel<RunnerSegmenter>()

    public init() {}

    /// Loads the model, so that the first long jump after the app opens does not wait for it. Errors are
    /// left to that jump to report.
    public static func preload() async {
        _ = try? await segmenter()
    }

    public func outlines(in video: URL, looks: [RunnerSegmenter.Look]) async throws -> RunnerOutlines {
        try await Self.segmenter().outlines(in: video, looks: looks)
    }

    private static func segmenter() async throws -> RunnerSegmenter {
        try await kept.value(for: "runner outlines") { try RunnerSegmenter() }.value
    }
}
