import AVFoundation
import CoreMedia
import Foundation

/// Drives S0…S5 for one video and produces the `RunnerPose` stream + a `BenchReport`.
///
/// Frames are read, detected, tracked, gated and cropped in order on the calling task; the pose
/// model and its decoder run on a `PoseWorker` behind them, up to `config.maxInFlight` frames deep
/// (規劃書 §04 管線並行). Nothing a frame's box depends on reads a pose (the tracker, the runner
/// pick and the start/end lines all work from boxes), so overlapping them changes no output:
/// poses and rows come out in frame order, the same as with `maxInFlight` 1, which runs every pose
/// before reading the next frame and is the sequential correctness reference (the "naive" row of
/// the §08 matrix).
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
        // The runner's box on every frame, known before the first pose; nil: found while reading.
        var followed: [Int: BBox]?
        if config.runnerSelection == .wholeTrack {
            let runner = try await wholeTrack(url: url, ranges: prescanResult.ranges, fps: videoInfo.nominalFPS)
            for ms in runner.detectMs { timer.record(.detect, ms: ms) }
            followed = runner.boxes
        }
        var crossedStart = config.regionOfInterest == nil || followed != nil
        var trackEnded = false
        var preRollBuffer: [Int] = []
        var startCandidateBuffer: [(projection: Double, frameIndex: Int)] = []

        // S4/S5 run on the pose worker while this loop reads, detects and crops the next frames
        // (規劃書 §04 管線並行). Up to `maxInFlight` frames are between cropped and posed; with 1
        // every pose finishes before the next frame is read, the sequential baseline.
        let poseWorker = PoseWorker(estimator: poseEstimator, decoder: decoder, spec: modelSpec)
        let window = InFlightWindow<PoseTicket, PoseWorker.Output>(capacity: config.maxInFlight - 1)

        // The start/end gate decides from boxes alone, as frames are read, but a frame's pose can
        // come back later. `released` lists the frames the gate let through, in frame order;
        // `readyToEmit` holds each frame's pose and row once known; `emitReady` emits released
        // frames in order as they become ready.
        var released: [Int] = []
        var nextRelease = 0
        var readyToEmit: [Int: Emission] = [:]

        func emitReady() {
            while nextRelease < released.count,
                  let emission = readyToEmit.removeValue(forKey: released[nextRelease]) {
                nextRelease += 1
                emittedPoseCount += 1
                if emission.pose.valid { validPoseCount += 1 }
                onPose(emission.pose)
                rows.append(emission.row)
            }
            // Frames the gate dropped (pre-roll beyond five, start candidates it reset, no
            // projection) are posed but never released; forget them once no buffer can still
            // release them, so memory stays at the gate's few frames, as in the sequential loop.
            let stillReleasable = [
                nextRelease < released.count ? released[nextRelease] : nil,
                preRollBuffer.first,
                startCandidateBuffer.first?.frameIndex,
            ].compactMap { $0 }.min()
            if let first = readyToEmit.keys.min(), first < (stillReleasable ?? .max) {
                readyToEmit = readyToEmit.filter { $0.key >= (stillReleasable ?? .max) }
            }
        }

        /// Server parity: retain at most five frames before the start line,
        /// require three monotonically advancing frames to confirm the start,
        /// then stop after releasing the first frame that reaches the end line.
        func consume(_ frameIndex: Int, projection: Double?) {
            guard !trackEnded else { return }
            guard followed == nil, let region = config.regionOfInterest else {
                released.append(frameIndex)
                return
            }
            guard let projection else { return }

            if !crossedStart {
                if projection < 0 {
                    startCandidateBuffer.removeAll(keepingCapacity: true)
                    preRollBuffer.append(frameIndex)
                    if preRollBuffer.count > 5 { preRollBuffer.removeFirst() }
                    return
                }

                if let previous = startCandidateBuffer.last?.projection,
                   projection <= previous {
                    startCandidateBuffer.removeAll(keepingCapacity: true)
                }
                startCandidateBuffer.append((projection, frameIndex))
                guard startCandidateBuffer.count >= 3 else { return }

                crossedStart = true
                released.append(contentsOf: preRollBuffer)
                released.append(contentsOf: startCandidateBuffer.map(\.frameIndex))
                preRollBuffer.removeAll(keepingCapacity: false)
                startCandidateBuffer.removeAll(keepingCapacity: false)
                if let span = region.pixelSpan, projection >= span {
                    trackEnded = true
                }
                return
            }

            released.append(frameIndex)
            if let span = region.pixelSpan, projection >= span {
                trackEnded = true
            }
        }

        /// Frames back from the pose worker: file their timings, make their poses and rows.
        func fileResults(_ results: [(ticket: PoseTicket, value: PoseWorker.Output)]) {
            for (ticket, output) in results { fileResult(ticket, output) }
        }

        func fileResult(_ ticket: PoseTicket, _ output: PoseWorker.Output) {
            timer.record(.poseInference, ms: output.inferenceMs)
            timer.record(.postproc, ms: output.postprocMs)
            let pose = RunnerPose(frameIndex: ticket.frameIndex, timestamp: ticket.timestamp,
                                  bbox: ticket.box, joints: output.joints, valid: true,
                                  bboxExtrapolated: ticket.extrapolated)
            let validRow = row(
                frameIndex: ticket.frameIndex, timestamp: ticket.timestamp, valid: true,
                extrapolated: ticket.extrapolated, detectMs: ticket.detectMs, warpMs: ticket.warpMs,
                poseInferenceMs: output.inferenceMs, postMs: output.postprocMs, thermal: thermal
            )
            readyToEmit[ticket.frameIndex] = (pose, validRow)
        }

        config.progressHandler?(.init(
            stage: .processing,
            currentFrame: 0,
            totalFrames: prescanResult.totalFrames,
            message: "Processing \(prescanResult.ranges.reduce(0) { $0 + $1.numFrames }) kept frames"
        ))

        do {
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

                var detectMs = 0.0, warpMs = 0.0
                let frameSize = frame.frameSize

                // S2 — detect (cadence) or extrapolate, then gate.
                let isDetectFrame = frame.frameIndex % config.detectorCadence == 0
                    || tracker.coastedFrames >= config.trackerStalenessLimit
                var box: BBox?
                var extrapolated = false

                if let followed {
                    box = followed[frame.frameIndex]
                    if box != nil { detectionFrames += 1 }
                } else if isDetectFrame {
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
                    if crossedStart {
                        let pose = RunnerPose(frameIndex: frame.frameIndex, timestamp: frame.timestamp,
                                              bbox: nil, joints: [], valid: false, bboxExtrapolated: extrapolated)
                        let invalidRow = row(
                            frameIndex: frame.frameIndex, timestamp: frame.timestamp, valid: false,
                            extrapolated: extrapolated, detectMs: detectMs, warpMs: 0, poseInferenceMs: 0,
                            postMs: 0, thermal: thermal
                        )
                        readyToEmit[frame.frameIndex] = (pose, invalidRow)
                        released.append(frame.frameIndex)
                        emitReady()
                    }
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
                warpMs = StageTimer.elapsedMs(since: w0)
                DebugLog.mark("Pipeline: frame \(frame.frameIndex) warp end ms=\(Int(warpMs))")

                if followed == nil { timer.record(.detect, ms: detectMs) }
                timer.record(.warp, ms: warpMs)

                // S4 + S5 — pose and decode on the pose worker; frames that finished come back here.
                let ticket = PoseTicket(frameIndex: frame.frameIndex, timestamp: frame.timestamp, box: box,
                                        extrapolated: extrapolated, detectMs: detectMs, warpMs: warpMs)
                let job = PoseWorker.Job(frameIndex: frame.frameIndex, crop: warp.crop, warp: warp.info)
                fileResults(try await window.submit(ticket, { try await poseWorker.pose(job) }))
                consume(frame.frameIndex, projection: config.regionOfInterest?.projection(box))
                emitReady()
                if trackEnded {
                    tracker.reset()
                    poseCropTracker.reset()
                }
            }
            fileResults(try await window.drain())
        } catch {
            // The sequential loop had posed and emitted every frame before the one that failed or
            // was cancelled: finish the frames still in the worker and emit what the gate released,
            // so callers see the same poses, and no prediction runs on past this run.
            fileResults(await window.settle())
            emitReady()
            throw error
        }
        emitReady()
        if nextRelease != released.count {
            throw RunnerPoseError.framesWithoutPose(released.count - nextRelease)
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

    /// Detects and tracks everyone in `ranges`, then picks the runner (`RunnerTrackChoice`).
    private func wholeTrack(
        url: URL,
        ranges: [PrescanFilter.FrameRange],
        fps: Double
    ) async throws -> (boxes: [Int: BBox], detectMs: [Double]) {
        let personTracker = ByteTracker()
        var tracks: RunnerTrackChoice.Tracks = [:]
        var detectMs: [Double] = []
        try await VideoFrameReader.forEachFrame(url: url, in: ranges) { frame in
            try Task.checkCancellation()
            let started = DispatchTime.now().uptimeNanoseconds
            let detections = try await detector.detect(frame.pixelBuffer, frameSize: frame.frameSize)
            detectMs.append(StageTimer.elapsedMs(since: started))
            let people = personTracker.update(detections.filter { $0.confidence >= config.detectorConf })
                .map { (id: $0.id, box: $0.box.truncatedToPixels) }
                .filter { $0.box.height >= config.minBoxHeight }
            if !people.isEmpty { tracks[frame.frameIndex] = people }
        }
        let choice = RunnerTrackChoice(
            fps: fps,
            frameCount: ranges.reduce(0) { $0 + $1.numFrames },
            region: config.regionOfInterest
        )
        let boxes = choice.runnerBoxes(in: tracks)
        DebugLog.mark(
            "Pipeline: whole tracks of \(Set(tracks.values.joined().map(\.id)).count) people, "
                + "the runner on \(boxes.count) frames"
        )
        return (boxes, detectMs)
    }

    // MARK: - small timing helpers

    private func row(frameIndex: Int, timestamp: CMTime, valid: Bool, extrapolated: Bool,
                     detectMs: Double, warpMs: Double, poseInferenceMs: Double, postMs: Double,
                     thermal: ThermalSampler) -> PerFrameRow {
        PerFrameRow(
            frameIndex: frameIndex,
            timeSeconds: timestamp.seconds,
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

/// What the frame loop knew about a frame when it handed the crop to the pose worker.
private struct PoseTicket {
    var frameIndex: Int
    var timestamp: CMTime
    var box: BBox
    var extrapolated: Bool
    var detectMs: Double
    var warpMs: Double
}
