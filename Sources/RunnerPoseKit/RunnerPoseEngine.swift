import AVFoundation
import CoreML
import Foundation

#if canImport(UIKit)
import UIKit
#endif

/// Public entry point (規劃書 §03 對外 API).
///
/// `actor` → one detector + one pose estimator, one run at a time. Within a run the two overlap
/// (`Config.maxInFlight`); neither is ever called concurrently with itself.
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

    /// Change how often the next runs detect; the loaded models stay.
    public func setDetectorCadence(_ cadence: Int) {
        config.detectorCadence = cadence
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
                        video: video,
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
        video: URL,
        conditions: BenchReport.Conditions,
        regionOfInterest: RunnerRegionOfInterest?,
        runnerSelection: RunnerSelection,
        onPose: @Sendable (RunnerPose) -> Void
    ) async throws {
        var conditions = conditions
        conditions.detectorModel = config.detectorModel.rawValue
        conditions.poseModelID = modelSpec.id
        conditions.detectorCadence = config.detectorCadence
        conditions.computeUnits = String(describing: config.computeUnits)
        conditions.maxInFlight = config.maxInFlight

        var runConfig = config
        runConfig.regionOfInterest = regionOfInterest
        runConfig.runnerSelection = runnerSelection
        let pipeline = PosePipeline(
            config: runConfig, detector: detector, modelSpec: modelSpec, poseEstimator: poseEstimator,
            cropWarp: cropWarp, decoder: decoder
        )
        let out = try await pipeline.run(url: video, conditions: conditions, onPose: onPose)
        lastReport = out.report
        lastPerFrameRows = out.perFrame
        BenchResultStore.shared.append(out.report, perFrame: out.perFrame)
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
