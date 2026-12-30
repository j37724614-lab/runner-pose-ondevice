import Foundation

/// One run of ``RunnerAnalysisEngine`` as it is told to the outside: the event stream, the trail on
/// disk, the resource trace and the stage list of the manifest, kept in step with each other.
///
/// Used by the run's own task only, one call at a time; ``emit`` may come from any task.
final class AnalysisRun: @unchecked Sendable {
    let runID: UUID
    let sampler = AnalysisResourceSampler()
    /// What the manifest says about the stages so far.
    private(set) var stages: [AnalysisStageResult] = []
    /// Removed when the run is over, whatever its outcome.
    var temporaryFile: URL?

    private let requestID: UUID
    private let clock: any AnalysisClock
    private let breadcrumbs: AnalysisBreadcrumbs?
    private let continuation: AsyncStream<AnalysisEvent>.Continuation
    private let emitting = NSLock()
    private var sequence = 0

    init(
        requestID: UUID,
        runID: UUID,
        clock: any AnalysisClock,
        breadcrumbs: AnalysisBreadcrumbs?,
        continuation: AsyncStream<AnalysisEvent>.Continuation
    ) {
        self.requestID = requestID
        self.runID = runID
        self.clock = clock
        self.breadcrumbs = breadcrumbs
        self.continuation = continuation
    }

    /// Ends the trace and removes the temporary file. Call it once, after the last event.
    func close() {
        sampler.stop()
        if let temporaryFile { try? FileManager.default.removeItem(at: temporaryFile) }
        temporaryFile = nil
    }

    func begin(_ stage: AnalysisStage) {
        sampler.setStage(stage)
        emit(stage, .started)
    }

    func complete(_ stage: AnalysisStage, durationSeconds: Double? = nil, warnings: [String] = []) {
        emit(stage, .completed)
        record(stage, .completed, durationSeconds: durationSeconds, warnings: warnings)
    }

    func skip(_ stage: AnalysisStage, warning: String) {
        emit(stage, .skipped, message: warning)
        record(stage, .skipped, warnings: [warning])
    }

    /// A stage that is one step: begun, done, completed unless it throws or the run was cancelled.
    func stage<Value>(_ stage: AnalysisStage, _ body: () throws -> Value) throws -> Value {
        begin(stage)
        let value = try body()
        try Task.checkCancellation()
        complete(stage)
        return value
    }

    /// The camera stages other phones ran, for the manifest; they are no events of this run.
    func addCameraStages(_ cameras: CameraStages) {
        record(.pose2d, .completed, durationSeconds: cameras.stored2D.durationSeconds)
        if let pose3D = cameras.pose3D {
            record(.pose3d, .completed, durationSeconds: pose3D.durationSeconds, warnings: pose3D.warnings)
        } else {
            record(.pose3d, .skipped, warnings: [RunnerAnalysisEngine.missing3DWarning])
        }
    }

    func fail(_ error: RunnerAnalysisError) {
        emit(.failed, .failed, error: error.failure)
    }

    /// Written to the trail before Flutter sees it, so an abort in the step that follows still
    /// leaves the step's start on disk.
    func emit(
        _ stage: AnalysisStage,
        _ status: AnalysisEventStatus,
        message: String? = nil,
        error: AnalysisFailure? = nil
    ) {
        var line = "\(stage.rawValue) \(status.rawValue)"
        if let message { line += " | \(message)" }
        if let error { line += " | \(error.code): \(error.message)" }
        emitting.lock()
        defer { emitting.unlock() }
        breadcrumbs?.mark(line)
        continuation.yield(AnalysisEvent(
            requestID: requestID,
            runID: runID,
            sequence: sequence,
            timestamp: clock.now(),
            stage: stage,
            status: status,
            message: message,
            error: error
        ))
        sequence += 1
    }

    private func record(
        _ stage: AnalysisStage,
        _ status: AnalysisStageStatus,
        durationSeconds: Double? = nil,
        warnings: [String] = []
    ) {
        guard let name = AnalysisResultStage(rawValue: stage.rawValue) else { return }
        stages.append(.init(
            name: name,
            status: status,
            durationSeconds: durationSeconds,
            warnings: warnings.isEmpty ? nil : warnings
        ))
    }
}
