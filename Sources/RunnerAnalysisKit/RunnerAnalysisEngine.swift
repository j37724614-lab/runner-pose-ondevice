import CryptoKit
import Foundation

public enum RunnerAnalysisError: Error, Sendable, Equatable {
    case invalidRequest(String)
    case cancelled
    case insufficientStorage(requiredBytes: Int64, availableBytes: Int64)
    case processingFailed(String)
    case storageFailed(String)

    var failure: AnalysisFailure {
        switch self {
        case .invalidRequest(let message):
            return AnalysisFailure(code: "invalid_request", message: message, retriable: false)
        case .cancelled:
            return AnalysisFailure(code: "cancelled", message: "Analysis was cancelled.", retriable: true)
        case .insufficientStorage(let required, let available):
            return AnalysisFailure(
                code: "insufficient_storage",
                message: "Local analysis needs \(required) bytes but only \(available) bytes are available.",
                retriable: true
            )
        case .processingFailed(let message):
            return AnalysisFailure(code: "processing_failed", message: message, retriable: true)
        case .storageFailed(let message):
            return AnalysisFailure(code: "storage_failed", message: message, retriable: true)
        }
    }
}

/// Step 7 supplies the adapter backed by RunnerPoseEngine. Step 6 deliberately
/// keeps this boundary small so engine lifecycle tests need no Core ML model.
public protocol Analysis2DProcessing: Sendable {
    func process(request: AnalysisRequest) async throws -> Analysis2DResult
}

public protocol AnalysisKinematicsProcessing: Sendable {
    func process(
        pose2D: Analysis2DResult,
        request: AnalysisRequest
    ) throws -> AnalysisKinematicsResult
}

public protocol AnalysisGaitProcessing: Sendable {
    func process(
        pose2D: Analysis2DResult,
        kinematics: AnalysisKinematicsResult?,
        request: AnalysisRequest
    ) throws -> AnalysisGaitResult
}

public protocol AnalysisResultStoring: Sendable {
    func finalize(
        manifest: AnalysisResultManifest,
        pose2D: Analysis2DResult,
        pose3D: Analysis3DResult?,
        kinematics: AnalysisKinematicsResult?,
        gait: AnalysisGaitResult?,
        resourceSampler: AnalysisResourceSampler?
    ) async throws -> StoredAnalysisResult
}

public protocol AnalysisClock: Sendable {
    func now() -> Date
}

public struct SystemAnalysisClock: AnalysisClock {
    public init() {}
    public func now() -> Date { Date() }
}

/// High-level Local analysis entry point. Flutter consumes this event stream;
/// individual pipeline stages remain private implementation details.
///
/// An analysis is two halves. The camera stages (2D, leg fix, 3D) need one camera's video and
/// nothing from the others; the joint stages (speed, gait, export) carry on from one camera to the
/// next. ``analyze(_:comparisonGroupID:)`` runs both here. When every phone analyses what it
/// filmed, each runs ``analyzeCamera(_:into:)`` and one phone runs
/// ``combine(partsAt:requestID:cameraCount:)`` on what they wrote; the result is the same.
public actor RunnerAnalysisEngine {
    private let pose2D: any Analysis2DProcessing
    private let pose3D: (any Analysis3DProcessing)?
    private let outliner: (any RunnerOutlining)?
    private let kinematics: any AnalysisKinematicsProcessing
    private let gait: any AnalysisGaitProcessing
    private let storage: any AnalysisResultStoring
    private let clock: any AnalysisClock
    private let breadcrumbs: AnalysisBreadcrumbs?
    private var activeTask: Task<Void, Never>?
    private var activeRunID: UUID?

    public init(
        pose2D: any Analysis2DProcessing,
        pose3D: (any Analysis3DProcessing)? = nil,
        outliner: (any RunnerOutlining)? = nil,
        kinematics: any AnalysisKinematicsProcessing = ServerAlignedKinematicsProcessor(),
        gait: any AnalysisGaitProcessing = ServerAlignedGaitProcessor(),
        storage: any AnalysisResultStoring,
        clock: any AnalysisClock = SystemAnalysisClock(),
        breadcrumbs: AnalysisBreadcrumbs? = nil
    ) {
        self.pose2D = pose2D
        self.pose3D = pose3D
        self.outliner = outliner
        self.kinematics = kinematics
        self.gait = gait
        self.storage = storage
        self.clock = clock
        self.breadcrumbs = breadcrumbs
    }

    /// The whole analysis of every camera in `request`. The `completed` event's message is the
    /// result bundle's path.
    public func analyze(
        _ request: AnalysisRequest,
        comparisonGroupID: UUID? = nil
    ) -> AsyncStream<AnalysisEvent> {
        start(requestID: request.requestID) { engine, run in
            try run.stage(.validating) { try Self.validate(request) }
            let detected2D = try await engine.detect2D(request, run: run)
            let cameras = try await engine.cameraStages(detected2D, request: request, run: run)
            return try await engine.jointStages(
                cameras, request: request, comparisonGroupID: comparisonGroupID, run: run
            )
        }
    }

    /// The camera stages of the one camera in `request`, whatever its index, written to
    /// `directory` as a ``CameraPart``. The `completed` event's message is that file's path.
    /// Fails when the runner is not in the video: a take must not be combined without a camera.
    /// Server's rules finish a long jump from its parts, not ``combine``. The camera at its pit (the
    /// one without a calibration) also writes a ``LandingPart``, for Server to measure the jump
    /// while the rest goes on, and with what this phone measured when the camera's `pit` is marked: the
    /// message of the completed `sync` event, which comes at any time after the 2D, is that file's path.
    /// The event is `skipped` when there is no landing to send.
    public func analyzeCamera(
        _ request: AnalysisRequest,
        into directory: URL
    ) -> AsyncStream<AnalysisEvent> {
        start(requestID: request.requestID) { engine, run in
            try run.stage(.validating) {
                try Self.validateInputs(request)
                guard request.cameras.count == 1 else {
                    throw RunnerAnalysisError.invalidRequest("A camera part needs exactly one camera.")
                }
            }
            var withoutOverlays = request
            withoutOverlays.outputPolicy.includeOverlays = false // as for any take of several cameras
            let request = withoutOverlays
            let detected2D = try await engine.detect2D(request, run: run)
            // Beside the 3D: that runs on the CPU, the outlines on the Neural Engine.
            async let landing: Void = engine.handOverLanding(of: detected2D, request: request, into: directory, run: run)
            let stages = try await engine.cameraStages(detected2D, request: request, run: run)
            await landing
            guard stages.corrected2D.frames.contains(where: \.valid) else {
                throw RunnerAnalysisError.processingFailed("No runner was found in this camera's video.")
            }
            return try run.stage(.export) {
                do {
                    let part = CameraPart(request: request, stages: stages, videoStart: Self.videoStart(for: request))
                    return try part.write(into: directory)
                } catch {
                    throw RunnerAnalysisError.storageFailed(String(describing: error))
                }
            }
        }
    }

    /// The joint stages on the parts of one take, in any order. Fails unless the parts are
    /// cameras 0..<`cameraCount` of take `requestID`, analysed with the same models and settings.
    /// The `completed` event's message is the result bundle's path.
    public func combine(
        partsAt urls: [URL],
        requestID: UUID,
        cameraCount: Int
    ) -> AsyncStream<AnalysisEvent> {
        start(requestID: requestID) { engine, run in
            let take = try run.stage(.validating) {
                let take = try CameraPart.joined(
                    urls.map(CameraPart.read(from:)), requestID: requestID, cameraCount: cameraCount
                )
                guard take.request.analysisKind != .longJump else {
                    throw RunnerAnalysisError.invalidRequest("A long jump is finished by Server.")
                }
                try Self.validate(take.request)
                return take
            }
            run.addCameraStages(take.stages)
            return try await engine.jointStages(
                take.stages, request: take.request, comparisonGroupID: nil, run: run
            )
        }
    }

    public func cancel() {
        activeTask?.cancel()
    }

    private func cancel(runID: UUID) {
        guard activeRunID == runID else { return }
        activeTask?.cancel()
    }

    /// Runs `work`, whose value is the finished file or bundle, and turns its outcome into the
    /// stream's last event. A run started while another is going cancels that one.
    private func start(
        requestID: UUID,
        _ work: @escaping @Sendable (RunnerAnalysisEngine, AnalysisRun) async throws -> URL
    ) -> AsyncStream<AnalysisEvent> {
        activeTask?.cancel()
        let runID = UUID()
        activeRunID = runID
        let (stream, continuation) = AsyncStream.makeStream(of: AnalysisEvent.self)
        let run = AnalysisRun(
            requestID: requestID,
            runID: runID,
            clock: clock,
            breadcrumbs: breadcrumbs,
            continuation: continuation
        )
        let breadcrumbs = breadcrumbs
        // The run keeps the engine until it is over: a caller that holds only the stream still gets
        // its last event.
        activeTask = Task {
            // Stages reach the trail through the task, without a parameter.
            await AnalysisBreadcrumbs.$current.withValue(breadcrumbs) {
                run.sampler.start(stage: .validating)
                defer { run.close() }
                do {
                    let output = try await work(self, run)
                    run.emit(.completed, .completed, message: output.path)
                } catch is CancellationError {
                    run.fail(.cancelled)
                } catch let error as RunnerAnalysisError {
                    run.fail(error)
                } catch {
                    run.fail(.processingFailed(String(describing: error)))
                }
            }
            continuation.finish()
            await self.finished(runID: runID)
        }
        continuation.onTermination = { [weak self] _ in
            Task { [weak self] in await self?.cancel(runID: runID) }
        }
        return stream
    }

    private func finished(runID: UUID) {
        guard activeRunID == runID else { return }
        activeTask = nil
        activeRunID = nil
    }

    private static func isAtPit(_ request: AnalysisRequest) -> Bool {
        request.analysisKind == .longJump && request.cameras[0].calibration == nil
    }

    /// nil when Server does not need it or the file cannot be taken apart: it then waits for the video.
    private static func videoStart(for request: AnalysisRequest) -> VideoExcerpt? {
        guard request.analysisKind == .longJump, !isAtPit(request) else { return nil }
        return try? VideoExcerpt(startOf: RunnerPose2DAdapter.videoURL(from: request.cameras[0].video.uri))
    }

    /// Only a head start for Server: without it the jump is measured when everything is there.
    private nonisolated func handOverLanding(
        of detected2D: Analysis2DResult,
        request: AnalysisRequest,
        into directory: URL,
        run: AnalysisRun
    ) async {
        guard Self.isAtPit(request) else { return }
        guard let outliner else { return run.emit(.sync, .skipped, message: "No model for the runner's outline.") }
        do {
            guard let part = try await LandingPart(
                poses: detected2D.frames, camera: request.cameras[0], outliner: outliner
            ) else {
                return run.emit(.sync, .skipped, message: "No landing was seen.")
            }
            let url = try part.write(into: directory, requestID: request.requestID)
            run.emit(.sync, .completed, message: url.path)
        } catch {
            run.emit(.sync, .skipped, message: String(describing: error))
        }
    }

    /// Where the runner's joints are in every camera of `request`.
    private func detect2D(_ request: AnalysisRequest, run: AnalysisRun) async throws -> Analysis2DResult {
        run.begin(.pose2d)
        let detected2D: Analysis2DResult
        do {
            detected2D = try await pose2D.process(request: request)
        } catch is CancellationError {
            throw RunnerAnalysisError.cancelled
        } catch {
            throw RunnerAnalysisError.processingFailed(String(describing: error))
        }
        run.temporaryFile = detected2D.overlayVideoURL
        try Task.checkCancellation()
        run.complete(.pose2d, durationSeconds: detected2D.durationSeconds)
        return detected2D
    }

    /// The leg fix and 3D: each camera of `request` on its own.
    private func cameraStages(
        _ detected2D: Analysis2DResult,
        request: AnalysisRequest,
        run: AnalysisRun
    ) async throws -> CameraStages {
        // Later stages measure along the same start -> end lines the 2D stage tracked with.
        let stageRequest = request.turningAround(cameraIndices: detected2D.reversedCameraIndices)
        // and, like Server, only analyse the frames between those lines. A long jump keeps every
        // frame: Server's rules pick theirs, past the end line too (the landing).
        let isLongJump = request.analysisKind == .longJump
        let tracked2D = isLongJump ? detected2D : TrackedStretch.trimmed(detected2D, request: stageRequest)
        // Server's leg fix for models that need it (Mix B) goes to every later stage, while
        // keypoints_2d.json keeps the model's own labels, as Server's does.
        // Then foot points that jumped for a frame are put back (Local only, not on Server).
        let corrected2D = FootJumpRepair.repaired(LegIdentityKalman.corrected(tracked2D, request: stageRequest))
        var stored2D = tracked2D
        stored2D.legIdentityKalmanCSV = corrected2D.legIdentityKalmanCSV

        var result3D: Analysis3DResult?
        if let pose3D {
            run.begin(.pose3d)
            do {
                result3D = try await pose3D.process(pose2D: corrected2D, request: stageRequest)
            } catch is CancellationError {
                throw RunnerAnalysisError.cancelled
            } catch let error as RunnerAnalysisError {
                throw error
            } catch {
                throw RunnerAnalysisError.processingFailed(String(describing: error))
            }
            try Task.checkCancellation()
            run.complete(
                .pose3d,
                durationSeconds: result3D?.durationSeconds,
                warnings: result3D?.warnings ?? []
            )
        } else {
            run.skip(.pose3d, warning: Self.missing3DWarning)
        }
        return CameraStages(stored2D: stored2D, corrected2D: corrected2D, pose3D: result3D)
    }

    /// Speed, gait and the result bundle: they follow the runner from one camera to the next.
    private func jointStages(
        _ cameras: CameraStages,
        request: AnalysisRequest,
        comparisonGroupID: UUID?,
        run: AnalysisRun
    ) async throws -> URL {
        let result2D = cameras.corrected2D
        let result3D = cameras.pose3D
        let stageRequest = request.turningAround(cameraIndices: result2D.reversedCameraIndices)

        run.begin(.speed)
        let kinematicsResult: AnalysisKinematicsResult
        do {
            kinematicsResult = try kinematics.process(pose2D: result2D, request: stageRequest)
        } catch let error as RunnerAnalysisError {
            throw error
        } catch {
            throw RunnerAnalysisError.processingFailed(String(describing: error))
        }
        try Task.checkCancellation()
        let storedKinematics: AnalysisKinematicsResult?
        if kinematicsResult.frames.isEmpty {
            storedKinematics = nil
            run.skip(
                .speed,
                warning: kinematicsResult.warnings.first
                    ?? "Distance, speed and acceleration need valid camera calibration."
            )
        } else {
            storedKinematics = kinematicsResult
            run.complete(
                .speed,
                durationSeconds: kinematicsResult.durationSeconds,
                warnings: kinematicsResult.warnings
            )
        }

        run.begin(.gait)
        let gaitResult: AnalysisGaitResult
        do {
            gaitResult = try gait.process(
                pose2D: result2D,
                kinematics: storedKinematics,
                request: stageRequest
            )
        } catch let error as RunnerAnalysisError {
            throw error
        } catch {
            throw RunnerAnalysisError.processingFailed(String(describing: error))
        }
        try Task.checkCancellation()
        run.complete(.gait, durationSeconds: gaitResult.durationSeconds, warnings: gaitResult.warnings)

        run.begin(.export)
        // Server's total_time_seconds is the runner's time over the tracked frames, and the
        // contract writes 0 when speed was not computed. Analysis time is in the stage durations.
        let totalTime = storedKinematics?.runTimeSeconds(
            fpsByCamera: Dictionary(
                stageRequest.cameras.map { ($0.cameraIndex, $0.video.fps) },
                uniquingKeysWith: { first, _ in first }
            )
        ) ?? 0
        var warnings = (result3D?.warnings ?? [])
            + kinematicsResult.warnings
            + gaitResult.warnings
        for cameraIndex in result2D.reversedCameraIndices.sorted() {
            warnings.append(
                "Camera \(cameraIndex): the runner moves from the clicked end line towards the start line; "
                    + "the start and end lines were swapped."
            )
        }
        if result3D == nil {
            warnings.append("MotionAGFormer 3D and angles are unavailable because the model is not bundled.")
        }
        if storedKinematics == nil {
            warnings.append("Distance, speed and acceleration were skipped because calibrated distance was unavailable.")
        }
        if request.cameras.count > 1 && request.outputPolicy.includeOverlays {
            warnings.append("Per-camera overlays are deferred to Step 19.")
        }
        let manifest = AnalysisResultManifest(
            requestID: request.requestID,
            runID: run.runID,
            comparisonGroupID: comparisonGroupID,
            createdAt: clock.now(),
            configSha256: try configurationHash(request),
            inputVideos: request.cameras.map {
                AnalysisInputVideoDescriptor(cameraIndex: $0.cameraIndex, sha256: $0.video.sha256)
            },
            stages: run.stages + [.init(name: .export, status: .completed)],
            summary: AnalysisSummary(
                totalTimeSeconds: totalTime,
                averageSpeedMPS: storedKinematics?.averageSpeedMPS,
                averageAccelerationMPS2: storedKinematics?.averageAccelerationMPS2,
                detectedSteps: gaitResult.steps.steps.count,
                averageCadenceSPM: gaitResult.steps.averageCadenceSPM,
                averageStepLengthM: gaitResult.steps.averageStepLengthM,
                maximumSpeedMPS: storedKinematics?.maximumSpeedMPS
            ),
            engine: AnalysisEngineDescriptor(
                name: "RunnerAnalysisKit",
                version: "0.1.0-shell",
                models: result2D.models + (result3D?.models ?? [])
            ),
            warnings: warnings
        )
        let storedResult: StoredAnalysisResult
        do {
            storedResult = try await storage.finalize(
                manifest: manifest,
                pose2D: cameras.stored2D,
                pose3D: result3D,
                kinematics: storedKinematics,
                gait: gaitResult,
                resourceSampler: run.sampler
            )
        } catch is CancellationError {
            throw RunnerAnalysisError.cancelled
        } catch let error as RunnerAnalysisError {
            throw error
        } catch {
            throw RunnerAnalysisError.storageFailed(String(describing: error))
        }
        try Task.checkCancellation()
        run.complete(.export)
        return storedResult.bundleURL
    }

    static let missing3DWarning =
        "\(CoreMLMotionAGFormerPredictor.resourceName) is not bundled; 3D and angles were skipped."

    /// `request` holds every camera of its take, 0, 1, 2...
    private static func validate(_ request: AnalysisRequest) throws {
        try validateInputs(request)
        let indices = request.cameras.map(\.cameraIndex)
        guard Set(indices).count == indices.count else {
            throw RunnerAnalysisError.invalidRequest("camera_index values must be unique.")
        }
        guard indices == Array(0..<indices.count) else {
            throw RunnerAnalysisError.invalidRequest(
                "camera_index values must be sorted, contiguous, and start at zero."
            )
        }
    }

    private static func validateInputs(_ request: AnalysisRequest) throws {
        guard request.schemaVersion == AnalysisContract.schemaVersion else {
            throw RunnerAnalysisError.invalidRequest("Unsupported schema version: \(request.schemaVersion)")
        }
        guard request.computeTargets.contains(.local) else {
            throw RunnerAnalysisError.invalidRequest("Local engine requires compute_targets to contain local.")
        }
        guard !request.cameras.isEmpty else {
            throw RunnerAnalysisError.invalidRequest("At least one camera is required.")
        }
        guard request.cameras.allSatisfy({
            $0.video.sha256.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
        }) else {
            throw RunnerAnalysisError.invalidRequest("Every input video needs a lowercase SHA-256 hash.")
        }
    }

    private func configurationHash(_ request: AnalysisRequest) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let digest = SHA256.hash(data: try encoder.encode(request))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}
