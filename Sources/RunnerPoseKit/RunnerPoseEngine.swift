import AVFoundation
import CoreML
import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// Public entry point (規劃書 §03 對外 API).
///
/// `actor` → one detector + one pose estimator, one run at a time: a run that is started during another
/// waits for its end. Within a run the two overlap (`Config.maxInFlight`); neither is ever called
/// concurrently with itself.
/// `BenchApp` and the `runner_pose` Flutter plugin both consume `poses(for:)`.
public actor RunnerPoseEngine {
    public private(set) var config: Config
    private var detector: PersonDetector
    private var modelSpec: PoseModelSpec
    private var poseEstimator: any PoseEstimator
    private var cropWarp: CropWarp
    private var decoder: any KeypointDecoder
    private var lastReport: BenchReport?
    private var lastPerFrameRows: [PerFrameRow] = []
    private var isRunning = false
    private var waitingRuns: [CheckedContinuation<Void, Never>] = []

    public init(config: Config = Config()) async throws {
        config.progressHandler?(.init(stage: .initializing, message: "Initializing detector and 2D pose model"))
        let spec = try PoseModelCatalog.runnableSpec(named: config.poseModelID)
        self.config = config
        self.detector = try DetectorFactory.make(config)
        self.modelSpec = spec
        self.poseEstimator = try PoseModelCatalog.makeEstimator(for: spec, config: config)
        self.cropWarp = try CropWarp(spec: spec, config: config)
        self.decoder = try PoseModelCatalog.decoder(for: spec, config: config)
    }

    /// Rebuild for a new detector / compute unit without recreating the actor.
    /// Used by the BenchApp picker between runs.
    public func reconfigure(_ config: Config) async throws {
        config.progressHandler?(.init(stage: .initializing, message: "Reconfiguring detector and 2D pose model"))
        let spec = try PoseModelCatalog.runnableSpec(named: config.poseModelID)
        let detector = try DetectorFactory.make(config)
        let estimator = try PoseModelCatalog.makeEstimator(for: spec, config: config)
        let warp = try CropWarp(spec: spec, config: config)
        let decoder = try PoseModelCatalog.decoder(for: spec, config: config)
        self.config = config
        self.detector = detector
        self.modelSpec = spec
        self.poseEstimator = estimator
        self.cropWarp = warp
        self.decoder = decoder
    }

    /// Change how many frames the next runs keep in flight; the loaded models stay.
    public func setMaxInFlight(_ depth: Int) {
        config.maxInFlight = depth
    }

    /// Size in pixels of `video`'s decoded frames, the space poses and lines are in.
    public static func frameSize(of video: URL) async throws -> CGSize {
        try await VideoFrameReader.info(for: video).frameSize
    }

    /// Load weights and JIT the graphs so the first real frame is not an outlier.
    public func warmUp() async {
        config.progressHandler?(.init(stage: .warmingUp, message: "Warming up detector"))
        await detector.warmUp()
        config.progressHandler?(.init(stage: .warmingUp, message: "Warming up \(modelSpec.id)"))
        await poseEstimator.warmUp()
    }

    /// Stream per-frame poses for `video`. Only frames inside the prescan valid ranges
    /// are emitted (plus `valid == false` markers for gated frames in those ranges).
    ///
    /// `nonisolated` so callers don't need `await` just to get the stream; the actual
    /// pipeline (`runToCompletion`) runs actor-isolated, so the detector / model
    /// instances are never touched concurrently.
    public nonisolated func poses(
        for video: URL,
        conditions: BenchReport.Conditions,
        regionOfInterest: RunnerRegionOfInterest? = nil,
        runnerSelection: RunnerSelection = .fromStartLine
    ) -> AsyncThrowingStream<RunnerPose, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.runToCompletion(
                        video: .file(video),
                        conditions: conditions,
                        regionOfInterest: regionOfInterest,
                        runnerSelection: runnerSelection
                    ) { pose in
                        continuation.yield(pose)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Actor-isolated pipeline run. `onPose` is called for every frame (Sendable closure).
    private func runToCompletion(
        video: PosePipeline.Video,
        conditions: BenchReport.Conditions,
        regionOfInterest: RunnerRegionOfInterest?,
        runnerSelection: RunnerSelection,
        onPose: @Sendable (RunnerPose) -> Void
    ) async throws {
        await waitForTurn()
        defer { giveTurn() }
        var conditions = conditions
        conditions.detectorModel = config.detectorModel.rawValue
        conditions.poseModelID = modelSpec.id
        conditions.detectorCadence = config.detectorCadence
        conditions.computeUnits = String(describing: config.computeUnits)
            + (config.detectorComputeUnits.map { ", detector \($0)" } ?? "")
        conditions.maxInFlight = config.maxInFlight

        var runConfig = config
        runConfig.regionOfInterest = regionOfInterest
        runConfig.runnerSelection = runnerSelection
        let pipeline = PosePipeline(
            config: runConfig, detector: detector, modelSpec: modelSpec, poseEstimator: poseEstimator,
            cropWarp: cropWarp, decoder: decoder
        )
        let out = try await pipeline.run(video, conditions: conditions, onPose: onPose)
        lastReport = out.report
        lastPerFrameRows = out.perFrame
        BenchResultStore.shared.append(out.report, perFrame: out.perFrame)
    }

    private func waitForTurn() async {
        if isRunning {
            await withCheckedContinuation { waitingRuns.append($0) } // `giveTurn` leaves `isRunning` set
        } else {
            isRunning = true
        }
    }

    private func giveTurn() {
        if waitingRuns.isEmpty { isRunning = false } else { waitingRuns.removeFirst().resume() }
    }

    /// Bundled model resources `config` loads, resolved exactly as the detector
    /// and the pose estimator resolve them. `visionHuman` has no model file.
    public static func modelResources(for config: Config) throws -> [(name: String, url: URL)] {
        var names: [String] = []
        if let detector = config.detectorModel.mlpackageName {
            names.append(detector)
        }
        let spec = try PoseModelCatalog.runnableSpec(named: config.poseModelID)
        guard let coreml = spec.coreml else {
            throw PoseModelSpecError.notRunnableOnDevice(spec.id)
        }
        names.append(coreml.resourceName)
        return try names.map { ($0, try ModelResources.locate($0).url) }
    }

    /// The `BenchReport` from the most recent completed `poses(for:)`.
    public func lastRun() -> BenchReport? { lastReport }

    /// Per-frame timing and footprint rows from the most recent completed run.
    public func lastRunPerFrameRows() -> [PerFrameRow] { lastPerFrameRows }

    /// Convenience: run to completion, collect poses, return with the report.
    public func analyze(
        _ video: URL,
        conditions: BenchReport.Conditions,
        regionOfInterest: RunnerRegionOfInterest? = nil,
        runnerSelection: RunnerSelection = .fromStartLine
    ) async throws -> (poses: [RunnerPose], report: BenchReport) {
        var poses: [RunnerPose] = []
        for try await p in self.poses(
            for: video,
            conditions: conditions,
            regionOfInterest: regionOfInterest,
            runnerSelection: runnerSelection
        ) { poses.append(p) }
        guard let report = lastReport else { throw RunnerPoseError.cancelled }
        return (poses, report)
    }

    /// `analyze` on a video while it is being filmed, at `fps` frames per second, with
    /// `RunnerSelection.wholeTrack`. The poses come once the recording is over, soon after it when the
    /// phone keeps up; their timestamps are those of the parts (`frameTimes(of:)` has the recording's).
    /// `frameCount` is how many frames were filmed.
    public func analyze(
        live video: LiveVideo,
        fps: Double,
        conditions: BenchReport.Conditions,
        regionOfInterest: RunnerRegionOfInterest? = nil
    ) async throws -> (poses: [RunnerPose], report: BenchReport, frameCount: Int) {
        let poses = PoseCollector()
        try await runToCompletion(
            video: .live(video, fps: fps), conditions: conditions, regionOfInterest: regionOfInterest,
            runnerSelection: .wholeTrack, onPose: poses.add
        )
        guard let report = lastReport else { throw RunnerPoseError.cancelled }
        return (poses.all, report, report.totals.totalVideoFrames)
    }

    /// When each frame of `video` is shown, in order.
    public static func frameTimes(of video: URL) async throws -> [CMTime] {
        try await VideoFrameReader.times(of: video)
    }

    /// Fill in device / OS / build fields the caller usually can't be bothered with.
    public static func baseConditions(
        videoName: String,
        implementationVariant: String = "naive",
        runIndex: Int = 0,
        warmupRuns: Int = 3
    ) -> BenchReport.Conditions {
        let battery = BenchmarkEnvironment.batteryLevel ?? -1
        let deviceModel = BenchmarkEnvironment.hardwareIdentifier
        var os = ProcessInfo.processInfo.operatingSystemVersionString
        #if canImport(UIKit)
        os = UIDevice.current.systemVersion
        #endif
        #if DEBUG
        let build = "debug"
        #else
        let build = "release"
        #endif
        return BenchReport.Conditions(
            detectorModel: "", detectorCadence: 0, computeUnits: "", maxInFlight: 0,
            videoName: videoName, videoFrames: 0, videoFPS: 0,
            deviceModel: deviceModel, osVersion: os, appBuild: build,
            startThermalState: ThermalSampler.name(ProcessInfo.processInfo.thermalState),
            startBatteryLevel: battery,
            implementationVariant: implementationVariant,
            runIndex: runIndex, warmupRuns: warmupRuns
        )
    }
}

/// What a run hands out, in order; read after its end.
private final class PoseCollector: @unchecked Sendable {
    private(set) var all: [RunnerPose] = []

    func add(_ pose: RunnerPose) { all.append(pose) }
}
