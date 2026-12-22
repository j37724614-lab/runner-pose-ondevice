import AVFoundation
import CoreMedia
import Foundation

/// Drives S0…S5 for one video and produces the `RunnerPose` stream + a `BenchReport`.
///
/// **This is the P1 naive baseline: strictly sequential, one frame at a time.**
/// The bounded-parallel version (five stages, depth-limited channel, back-pressure)
/// is the headline P2 optimisation — see 規劃書 §04 管線並行. Keep this version around
/// as the correctness reference and the "naive" row in the §08 matrix.
struct PosePipeline {
    let config: Config
    let detector: PersonDetector
    let modelSpec: PoseModelSpec
    let poseEstimator: any PoseEstimator
    let cropWarp: CropWarp
    let decoder: any KeypointDecoder

    struct Output {
        var report: BenchReport
        var perFrame: [PerFrameRow]
    }

    func run(
        url: URL,
        conditions base: BenchReport.Conditions,
        onPose: (RunnerPose) -> Void
    ) async throws -> Output {
        DebugLog.mark("Pipeline: begin url=\(url.lastPathComponent)")
        let wall0 = Date()
        var timer = StageTimer()
        let mem = MemorySampler(); mem.start()
        let thermal = ThermalSampler(); thermal.start()
        defer { mem.stop(); thermal.stop() }

        // ---- S0 prescan ----
        let prescan = PrescanFilter(config: self.config, detector: detector)
        let prescanT0 = DispatchTime.now().uptimeNanoseconds
        let prescanResult = try await prescan.scan(url: url)
        timer.record(.prescan, ms: Double(DispatchTime.now().uptimeNanoseconds - prescanT0) / 1_000_000)
        DebugLog.mark(
            "Pipeline: prescan done ranges=\(prescanResult.ranges.count) keptFrames=\(prescanResult.ranges.reduce(0) { $0 + $1.numFrames }) totalFrames=\(prescanResult.totalFrames)"
        )

        // ---- Run direction: turn the start/end lines when the runner moves end -> start ----
        let runReversed = self.config.regionOfInterest.flatMap { region in
            region.pixelSpan.map {
                RunDirection.runsAgainstLines(prescanResult.runnerProjections, pixelSpan: $0)
            }
        } ?? false
        var orientedConfig = self.config
        if runReversed {
            orientedConfig.regionOfInterest = orientedConfig.regionOfInterest?.reversed
            DebugLog.mark("Pipeline: runner moves from the end line towards the start line; lines swapped")
        }
        let config = orientedConfig

        // ---- S1..S5 over the valid ranges ----
        let videoInfo = try await VideoFrameReader.info(for: url)
        DebugLog.mark(
            "Pipeline: video info fps=\(videoInfo.nominalFPS) size=\(Int(videoInfo.frameSize.width))x\(Int(videoInfo.frameSize.height)) totalFrames=\(videoInfo.totalFrames)"
        )
        var tracker = BBoxTracker()
        // Server's person tracking (pass1.py): every confident person box goes through ByteTrack,
        // the runner is one track, and its box is the track's Kalman box truncated to pixels.
        let personTracker = ByteTracker()
        var runnerTrackID: Int?
        var poseCropTracker = PoseCropBoxTracker()
        var rows: [PerFrameRow] = []
        var emittedPoseCount = 0
        var validPoseCount = 0
        var detectionFrames = 0
        var extrapolatedFrames = 0
        var skippedByGate = 0
        typealias Emission = (pose: RunnerPose, row: PerFrameRow)
        var crossedStart = config.regionOfInterest == nil
        var trackEnded = false
        var preRollBuffer: [Emission] = []
        var startCandidateBuffer: [(projection: Double, emission: Emission)] = []

        func emit(_ emission: Emission) {
            emittedPoseCount += 1
            if emission.pose.valid { validPoseCount += 1 }
            onPose(emission.pose)
            rows.append(emission.row)
        }

        /// Server parity: retain at most five frames before the start line,
        /// require three monotonically advancing frames to confirm the start,
        /// then stop after emitting the first frame that reaches the end line.
        func consume(_ emission: Emission, projection: Double?) {
            guard !trackEnded else { return }
            guard let region = config.regionOfInterest else {
                emit(emission)
                return
            }
            guard let projection else { return }

            if !crossedStart {
                if projection < 0 {
                    startCandidateBuffer.removeAll(keepingCapacity: true)
                    preRollBuffer.append(emission)
                    if preRollBuffer.count > 5 { preRollBuffer.removeFirst() }
                    return
                }

                if let previous = startCandidateBuffer.last?.projection,
                   projection <= previous {
                    startCandidateBuffer.removeAll(keepingCapacity: true)
                }
                startCandidateBuffer.append((projection, emission))
                guard startCandidateBuffer.count >= 3 else { return }

                crossedStart = true
                preRollBuffer.forEach(emit)
                startCandidateBuffer.forEach { emit($0.emission) }
                preRollBuffer.removeAll(keepingCapacity: false)
                startCandidateBuffer.removeAll(keepingCapacity: false)
                if let span = region.pixelSpan, projection >= span {
                    trackEnded = true
                }
                return
            }

            emit(emission)
            if let span = region.pixelSpan, projection >= span {
                trackEnded = true
            }
        }
        config.progressHandler?(.init(
            stage: .processing,
            currentFrame: 0,
            totalFrames: prescanResult.totalFrames,
            message: "Processing \(prescanResult.ranges.reduce(0) { $0 + $1.numFrames }) kept frames"
        ))

        try await VideoFrameReader.forEachFrame(url: url, in: prescanResult.ranges) { frame in
            try Task.checkCancellation()
            guard !trackEnded else { return }
            if emittedPoseCount == 0 || emittedPoseCount % 30 == 0 {
                config.progressHandler?(.init(
                    stage: .processing,
                    currentFrame: frame.frameIndex,
                    totalFrames: prescanResult.totalFrames,
                    message: "Processing frame \(frame.frameIndex)"
                ))
            }

            var detectMs = 0.0, warpMs = 0.0, postMs = 0.0
            let frameSize = frame.frameSize

            // S2 — detect (cadence) or extrapolate, then gate.
            let isDetectFrame = frame.frameIndex % config.detectorCadence == 0
                || tracker.coastedFrames >= config.trackerStalenessLimit
            var box: BBox?
            var extrapolated = false

            if isDetectFrame {
                DebugLog.mark("Pipeline: frame \(frame.frameIndex) detect begin")
                let dT0 = DispatchTime.now().uptimeNanoseconds
                let dets = try await detector.detect(frame.pixelBuffer, frameSize: frameSize)
                detectMs = Double(DispatchTime.now().uptimeNanoseconds - dT0) / 1_000_000
                DebugLog.mark("Pipeline: frame \(frame.frameIndex) detect end dets=\(dets.count) ms=\(Int(detectMs))")
                typealias Candidate = (id: Int, detection: Detection)
                let tracked: [ByteTracker.Track] = personTracker.update(
                    dets.filter { $0.confidence >= config.detectorConf }
                )
                let tracks: [Candidate] = tracked
                    .map { (id: $0.id, detection: Detection(box: $0.box.truncatedToPixels, confidence: $0.score)) }
                    .filter { detector.qualifies($0.detection, config: config) }
                // Once past the start line the runner stays the same track; before it, and when
                // that track is gone, the rule that picked a detection picks a track.
                var runner: Candidate? = crossedStart ? tracks.first(where: { $0.id == runnerTrackID }) : nil
                if runner == nil, let picked = detector.pickRunner(
                    tracks.map(\.detection),
                    near: crossedStart ? tracker.lastBox : nil,
                    frameSize: frameSize,
                    config: config,
                    preferNearestStart: !crossedStart
                ) {
                    runner = tracks.first(where: { $0.detection.box == picked.box })
                }
                if let runner {
                    runnerTrackID = runner.id
                    tracker.observe(box: runner.detection.box, frame: frame.frameIndex)
                    box = runner.detection.box
                    detectionFrames += 1
                } else {
                    tracker.reset()
                    poseCropTracker.reset()
                }
            } else if let predicted = tracker.predict(frame: frame.frameIndex) {
                if config.regionOfInterest?.contains(predicted) ?? true {
                    box = predicted
                    extrapolated = true
                    extrapolatedFrames += 1
                } else {
                    tracker.reset()
                    poseCropTracker.reset()
                }
            }

            guard let box else {
                poseCropTracker.reset()
                skippedByGate += 1
                DebugLog.mark("Pipeline: frame \(frame.frameIndex) skipped by gate")
                let pose = RunnerPose(frameIndex: frame.frameIndex, timestamp: frame.timestamp,
                                      bbox: nil, joints: [], valid: false, bboxExtrapolated: extrapolated)
                let invalidRow = row(
                    frame, valid: false, extrapolated: extrapolated,
                    detectMs: detectMs, warpMs: 0, poseInferenceMs: 0, postMs: 0, thermal: thermal
                )
                if crossedStart { emit((pose, invalidRow)) }
                return
            }

            // S3 — crop & warp
            // Keep the runner's tracked box for output/ROI/kinematics. HRNet gets a
            // temporally stabilized crop so a one-frame tight detection does not crop limbs.
            let poseCropBox = modelSpec.output.kind == .simcc
                ? box
                : poseCropTracker.cropBox(
                    for: box,
                    frame: frame.frameIndex,
                    frameSize: frameSize,
                    centerAlpha: config.poseCropCenterAlpha,
                    shrinkRetention: config.poseCropShrinkRetention
                )
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) warp begin")
            let w0 = DispatchTime.now().uptimeNanoseconds
            let warp = try cropWarp.makeCrop(from: frame.pixelBuffer, box: poseCropBox,
                                             frameSize: frameSize)
            warpMs = ms(since: w0)
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) warp end ms=\(Int(warpMs))")

            // S4 — Pose inference
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) \(modelSpec.id) begin")
            let poseStarted = DispatchTime.now().uptimeNanoseconds
            let prediction = try poseEstimator.predictOutput(crop: warp.crop)
            let poseInferenceMs = ms(since: poseStarted)
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) \(modelSpec.id) end ms=\(Int(poseInferenceMs))")

            // S5 — Decode into source pixels, then reorder to WholeBody23.
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) postproc begin")
            let p0 = DispatchTime.now().uptimeNanoseconds
            let native = try decoder.decode(prediction, center: warp.info.center, scale: warp.info.scale)
            let joints = CanonicalJoints.map(native, spec: modelSpec)
            postMs = ms(since: p0)
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) postproc end ms=\(Int(postMs))")

            timer.record(.detect, ms: detectMs)
            timer.record(.warp, ms: warpMs)
            timer.record(.poseInference, ms: poseInferenceMs)
            timer.record(.postproc, ms: postMs)

            let pose = RunnerPose(frameIndex: frame.frameIndex, timestamp: frame.timestamp,
                                  bbox: box, joints: joints, valid: true, bboxExtrapolated: extrapolated)
            let validRow = row(
                frame, valid: true, extrapolated: extrapolated,
                detectMs: detectMs, warpMs: warpMs, poseInferenceMs: poseInferenceMs, postMs: postMs,
                thermal: thermal
            )
            consume((pose, validRow), projection: config.regionOfInterest?.projection(box))
            if trackEnded {
                tracker.reset()
                poseCropTracker.reset()
            }
        }

        // ---- assemble report ----
        let wall = Date().timeIntervalSince(wall0)
        let processed = validPoseCount
        DebugLog.mark("Pipeline: end poses=\(emittedPoseCount) valid=\(processed) wall=\(String(format: "%.2f", wall))s")
        config.progressHandler?(.init(
            stage: .finished,
            currentFrame: prescanResult.totalFrames,
            totalFrames: prescanResult.totalFrames,
            message: "Finished: \(processed) valid poses"
        ))
        var conditions = base
        conditions.videoFrames = prescanResult.totalFrames
        conditions.videoFPS = videoInfo.nominalFPS
        conditions.startThermalState = thermal.transitions.first?.state ?? "unknown"

        var stages: [String: StageStats] = [:]
        for s in StageTimer.Stage.allCases {
            if let st = timer.summary(for: s, warmup: 0) { stages[s.rawValue] = st }
        }

        let startBattery = conditions.startBatteryLevel >= 0 ? conditions.startBatteryLevel : nil
        let endBattery = BenchmarkEnvironment.batteryLevel
        let batteryChange: Double?
        if let startBattery, let endBattery {
            batteryChange = endBattery - startBattery
        } else {
            batteryChange = nil
        }

        let report = BenchReport(
            id: UUID(),
            startedAt: wall0,
            conditions: conditions,
            totals: .init(
                wallClockSeconds: wall,
                framesProcessed: processed,
                framesSkippedByGate: skippedByGate,
                validRangeFrames: prescanResult.ranges.reduce(0) { $0 + $1.numFrames },
                totalVideoFrames: prescanResult.totalFrames,
                effectiveFPS: wall > 0 ? Double(emittedPoseCount) / wall : 0,
                modelLoadSeconds: poseEstimator.loadSeconds,
                prescanSeconds: prescanResult.elapsed,
                prescanKeptRatio: prescanResult.keptRatio,
                detectionFrames: detectionFrames,
                extrapolatedFrames: extrapolatedFrames
            ),
            stages: stages,
            memory: .init(
                peakMB: mem.peakMB,
                samplesMB: mem.samplesMB,
                receivedMemoryWarning: mem.receivedMemoryWarning
            ),
            thermal: thermal.transitions,
            power: .init(
                startBatteryLevel: startBattery,
                endBatteryLevel: endBattery,
                batteryLevelChange: batteryChange
            ),
            perFrameCSVName: nil,
            runReversed: runReversed
        )
        return Output(report: report, perFrame: rows)
    }

    // MARK: - small timing helpers

    private func row(_ f: DecodedFrame, valid: Bool, extrapolated: Bool,
                     detectMs: Double, warpMs: Double, poseInferenceMs: Double, postMs: Double,
                     thermal: ThermalSampler) -> PerFrameRow {
        PerFrameRow(
            frameIndex: f.frameIndex,
            timeSeconds: f.timestamp.seconds,
            valid: valid,
            bboxExtrapolated: extrapolated,
            decodeMs: 0, // S1 timing is folded into the stream; TODO(mac): expose per-frame decode
            detectMs: detectMs,
            warpMs: warpMs,
            hrnetMs: poseInferenceMs,
            postprocMs: postMs,
            thermalState: ThermalSampler.name(ProcessInfo.processInfo.thermalState),
            footprintMB: MemorySampler.footprintMB() ?? 0
        )
    }
}

/// Milliseconds elapsed since a `DispatchTime.now().uptimeNanoseconds` mark.
private func ms(since t0: UInt64) -> Double {
    Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000
}
