import CoreML
import CoreMedia
import Foundation
import RunnerPoseKit

/// Step 7 adapter that keeps RunnerPoseKit usable on its own while making its
/// existing S0-S5 pipeline an implementation detail of RunnerAnalysisEngine.
public actor RunnerPose2DAdapter: Analysis2DProcessing {
    /// Nil: the app's configuration.
    private let config: Config?
    private let live: LiveCameraPoses?

    /// `live`: the 2D of the request's only camera, begun while it was filmed.
    public init(live: LiveCameraPoses? = nil) {
        self.config = nil
        self.live = live
    }

    /// The 2D models and settings the app analyses with. A build without the model's package
    /// fails with modelResourceMissing instead of quietly using another model.
    ///
    /// MobileOne-S4 with the detector on every 2nd frame. Running: 12-22 % less 2D time on iPad (3)
    /// than Mix B on every frame, with steps as close to Server's (three videos S4 was not trained
    /// on, 2026-12-28). Neither change alone is faster. Long jump: take-off and landing as close to
    /// the 27 labelled jumps as with Mix B, but S4's toe can be 2 cm further back on the board, so a
    /// foul by less than that may be missed (docs/longjump_on_device.md).
    ///
    /// The detector is the one for 16:9 video, as phones film; `detector(for:)` checks the video.
    public static func appConfig() -> Config {
        var config = Config()
        config.detectorModel = .yolo26lWide
        config.poseModelID = PoseModelCatalog.appModelID
        config.detectorCadence = 2
        return config
    }

    /// The detector that fits every video of `request`.
    public static func detector(for request: AnalysisRequest) async throws -> DetectorModel {
        for camera in request.cameras {
            let size = try await RunnerPoseEngine.frameSize(of: videoURL(from: camera.video.uri))
            guard DetectorModel.forFrames(of: size) == .yolo26lWide else { return .yolo26l }
        }
        return .yolo26lWide
    }

    public init(config: Config) {
        self.config = config
        self.live = nil
    }

    /// The detector and the 2D model as one analysis left them, for the next one.
    private struct LoadedModels: Sendable {
        var engine: RunnerPoseEngine
        var descriptors: [AnalysisModelDescriptor]
        /// Loaded by `preload()` when the app opened, not by an analysis.
        var preloaded: Bool
        /// Seconds spent creating the models, warming them up and hashing their files.
        var buildSeconds: Double
        var warmUpSeconds: Double
        var fingerprintSeconds: Double
    }

    private static let kept = KeptModel<LoadedModels>()

    /// Loads the models an analysis with `init()` uses, so that the first one after the app opens
    /// does not wait for them. An analysis that starts before this finishes waits for it instead of
    /// loading again. Errors are left to that analysis to report.
    public static func preload() async {
        _ = try? await models(for: appConfig(), preloaded: true)
    }

    private static func models(
        for config: Config,
        preloaded: Bool
    ) async throws -> (value: LoadedModels, reused: Bool) {
        try await kept.value(for: modelKey(config)) {
            let started = Date()
            let engine = try await RunnerPoseEngine(config: config)
            let built = Date()
            await engine.warmUp()
            let warmed = Date()
            let descriptors = try RunnerPoseEngine.modelResources(for: config).map { resource in
                try ModelFingerprint.descriptor(
                    name: resource.name,
                    url: resource.url,
                    computeUnits: config.computeUnits
                )
            }
            return LoadedModels(
                engine: engine,
                descriptors: descriptors,
                preloaded: preloaded,
                buildSeconds: built.timeIntervalSince(started),
                warmUpSeconds: warmed.timeIntervalSince(built),
                fingerprintSeconds: Date().timeIntervalSince(warmed)
            )
        }
    }

    /// The loaded 2D models for `config`.
    static func engine(for config: Config) async throws -> RunnerPoseEngine {
        try await models(for: config, preloaded: false).value.engine
    }

    public func process(request: AnalysisRequest) async throws -> Analysis2DResult {
        var config = self.config ?? Self.appConfig()
        if self.config == nil { config.detectorModel = try await Self.detector(for: request) }
        let spec = try PoseModelCatalog.runnableSpec(named: config.poseModelID)
        AnalysisBreadcrumbs.mark(
            "loading 2D models detector=\(config.detectorModel.rawValue) pose=\(config.poseModelID) "
                + "detectEvery=\(config.detectorCadence) "
                + "computeUnits=\(ModelFingerprint.label(config.computeUnits))"
        )
        let setupStarted = Date()
        let (loaded, reused) = try await Self.models(for: config, preloaded: false)
        let setupSeconds = Date().timeIntervalSince(setupStarted)
        AnalysisBreadcrumbs.mark(
            reused
                ? "2D models reused (\(loaded.preloaded ? "preloaded when the app opened" : "kept from an earlier analysis"))"
                : "2D models loaded"
        )
        let engine = loaded.engine
        let models = loaded.descriptors
        // `seconds` is what this analysis waited; the rest describe the load that made the models.
        let modelSetup: [String: Any] = [
            "reused": reused,
            "preloaded": loaded.preloaded,
            "seconds": setupSeconds,
            "build_seconds": loaded.buildSeconds,
            "warm_up_seconds": loaded.warmUpSeconds,
            "fingerprint_seconds": loaded.fingerprintSeconds,
        ]
        var liveRun: [String: Any]?
        var frames: [Pose2DFrame] = []
        var reports: [Any] = []
        var perFrameLines = ["camera_index," + PerFrameRow.csvHeader]
        var durationSeconds: Double = 0
        let cameras = request.cameras.sorted { $0.cameraIndex < $1.cameraIndex }
        var singleCameraPoses: [RunnerPose]?
        var reversedCameraIndices: Set<Int> = []

        for camera in cameras {
            try Task.checkCancellation()
            let videoURL = try Self.videoURL(from: camera.video.uri)
            AnalysisBreadcrumbs.mark("2D camera \(camera.cameraIndex) started: \(videoURL.lastPathComponent)")
            let conditions = RunnerPoseEngine.baseConditions(
                videoName: videoURL.lastPathComponent,
                implementationVariant: "runner-analysis-kit-camera-\(camera.cameraIndex)"
            )
            let started = Date()
            let output: (poses: [RunnerPose], report: BenchReport)
            let rows: [PerFrameRow]
            if let found = try await foundLive(camera, of: request, detector: config.detectorModel) {
                output = (found.poses, found.report)
                rows = found.rows
                liveRun = ["parts": found.partCount, "seconds_after_recording": found.secondsAfterRecording]
            } else {
                output = try await engine.analyze(
                    videoURL,
                    conditions: conditions,
                    regionOfInterest: Self.regionOfInterest(from: camera.calibration),
                    // The pit camera has no lines, and the runway camera shows the landing past its own.
                    runnerSelection: request.analysisKind == .longJump ? .wholeTrack : .fromStartLine
                )
                rows = await engine.lastRunPerFrameRows()
            }
            if output.report.runReversed == true {
                reversedCameraIndices.insert(camera.cameraIndex)
                AnalysisBreadcrumbs.mark(
                    "2D camera \(camera.cameraIndex): runner moves end line -> start line, lines swapped"
                )
            }
            if cameras.count == 1 {
                singleCameraPoses = output.poses
            }
            frames.append(contentsOf: output.poses.map {
                Self.contractFrame($0, cameraIndex: camera.cameraIndex)
            })
            // not the report's: of a live run that has the whole recording in it
            durationSeconds += Date().timeIntervalSince(started)
            perFrameLines.append(contentsOf: rows.map {
                "\(camera.cameraIndex)," + $0.csvLine
            })
            if let object = try? JSONSerialization.jsonObject(with: output.report.jsonData()) {
                reports.append(object)
            }
        }

        let overlayURL: URL?
        if request.outputPolicy.includeOverlays,
           let camera = cameras.first,
           let singleCameraPoses {
            let videoURL = try Self.videoURL(from: camera.video.uri)
            let destination = FileManager.default.temporaryDirectory
                .appendingPathComponent("runner-pose-overlay-\(UUID().uuidString).mp4")
            do {
                overlayURL = try await RunnerPoseVideoExporter.exportOverlayVideo(
                    sourceURL: videoURL,
                    poses: singleCameraPoses,
                    outputURL: destination
                )
            } catch {
                try? FileManager.default.removeItem(at: destination)
                throw error
            }
        } else {
            overlayURL = nil
        }
        var diagnosed: [String: Any] = ["camera_reports": reports, "model_setup": modelSetup]
        diagnosed["live"] = liveRun
        let diagnostics = try? JSONSerialization.data(
            withJSONObject: diagnosed,
            options: [.prettyPrinted, .sortedKeys]
        )
        return Analysis2DResult(
            frames: frames,
            durationSeconds: durationSeconds,
            diagnosticsJSON: diagnostics,
            perFrameDiagnosticsCSV: Data((perFrameLines.joined(separator: "\n") + "\n").utf8),
            overlayVideoURL: overlayURL,
            models: models,
            legIdentityDPEnabled: spec.legIdentityDPEnabled,
            legIdentityKalmanEnabled: spec.legIdentityKalmanEnabled,
            reversedCameraIndices: reversedCameraIndices
        )
    }

    /// What was found while `camera` filmed; nil when there is nothing, or nothing that can be used.
    func foundLive(
        _ camera: AnalysisCamera, of request: AnalysisRequest, detector: DetectorModel
    ) async throws -> LiveCameraPoses.Found? {
        guard let live, live.requestID == request.requestID, request.analysisKind == .longJump,
              request.cameras.count == 1 else { return nil }
        do {
            let found = try await live.poses(for: camera, detector: detector)
            AnalysisBreadcrumbs.mark(
                "2D found while filming: \(found.frameCount) frames in \(found.partCount) parts, done "
                    + String(format: "%.2f s after the last part", found.secondsAfterRecording)
            )
            return found
        } catch {
            try Task.checkCancellation()
            AnalysisBreadcrumbs.mark("2D while filming cannot be used, the whole video is analysed: \(error)")
            return nil
        }
    }

    /// Everything in `config` that goes into building the models: the configuration without
    /// its progress callback. A different key loads the models anew.
    static func modelKey(_ config: Config) -> String {
        Mirror(reflecting: config).children
            .filter { $0.label != "progressHandler" }
            .map { "\($0.label ?? "?")=\(String(reflecting: $0.value))" }
            .joined(separator: ";")
    }

    static func contractFrame(_ pose: RunnerPose, cameraIndex: Int) -> Pose2DFrame {
        Pose2DFrame(
            cameraIndex: cameraIndex,
            sourceFrame: pose.frameIndex,
            timestampSeconds: pose.timestamp.seconds,
            bbox: pose.bbox.map {
                Pose2DBoundingBox(x1: $0.x1, y1: $0.y1, x2: $0.x2, y2: $0.y2)
            },
            joints: pose.joints.map { Pose2DJoint(x: $0.x, y: $0.y, score: $0.score) },
            valid: pose.valid,
            bboxExtrapolated: pose.bboxExtrapolated
        )
    }

    static func regionOfInterest(
        from calibration: AnalysisCalibration?
    ) -> RunnerRegionOfInterest? {
        guard let calibration else { return nil }
        if let start = calibration.startLine, start.count == 2,
           let end = calibration.endLine, end.count == 2 {
            return RunnerRegionOfInterest(points: [
                RunnerRegionPoint(x: start[0].x, y: start[0].y),
                RunnerRegionPoint(x: end[0].x, y: end[0].y),
                RunnerRegionPoint(x: end[1].x, y: end[1].y),
                RunnerRegionPoint(x: start[1].x, y: start[1].y),
            ])
        }
        guard let x = calibration.roiX, x.count == 2,
              let y = calibration.roiY, y.count == 2 else { return nil }
        return RunnerRegionOfInterest(points: [
            RunnerRegionPoint(x: x[0], y: y[0]),
            RunnerRegionPoint(x: x[1], y: y[0]),
            RunnerRegionPoint(x: x[1], y: y[1]),
            RunnerRegionPoint(x: x[0], y: y[1]),
        ])
    }

    static func videoURL(from uri: String) throws -> URL {
        let url: URL
        if let parsed = URL(string: uri), parsed.isFileURL {
            url = parsed
        } else {
            url = URL(fileURLWithPath: uri)
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw RunnerAnalysisError.invalidRequest("Input video does not exist: \(url.path)")
        }
        return url
    }
}
