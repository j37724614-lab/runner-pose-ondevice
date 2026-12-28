import AVFoundation
import CoreMedia
import Foundation

/// Drives S0…S5 for one video and produces the `RunnerPose` stream + a `BenchReport`.
///
/// Frames are read, detected, tracked, cropped and gated in order on the calling task; the pose
/// model and its decoder run on a `PoseWorker` behind them, up to `config.maxInFlight` frames deep
/// (規劃書 §04 管線並行). Nothing a frame's box depends on reads a pose (the tracker, the runner
/// pick and the start/end lines all work from boxes), so only the frames `StartEndGate` releases
/// are posed, and overlapping them changes no output: poses and rows come out in frame order, the
/// same as with `maxInFlight` 1, which waits for every pose and is the sequential correctness
/// reference.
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
        var personTracker = ByteTracker()
        var runnerTrackID: Int?
        var poseCropTracker = PoseCropBoxTracker()
        // Frames read since the last detection, waiting for the next one to settle their boxes.
        var held: [DecodedFrame] = []
        var trackerBeforeHeld: ByteTracker?
        var rows: [PerFrameRow] = []
        var emittedPoseCount = 0
        var validPoseCount = 0
        var detectionFrames = 0
        var extrapolatedFrames = 0
        var skippedByGate = 0
        // The runner's box on every frame, known before the first pose; nil: found while reading.
        var followed: [Int: BBox]?
        if config.runnerSelection == .wholeTrack {
            let runner = try await wholeTrack(url: url, prescan: prescanResult, fps: videoInfo.nominalFPS)
            for ms in runner.detectMs { timer.record(.detect, ms: ms) }
            followed = runner.boxes
        }

        // S4/S5 run on the pose worker while this loop reads, detects and crops the next frames
        // (規劃書 §04 管線並行). Only frames the gate releases go in, in frame order, so the window
        // hands them back in the order they are emitted. With `maxInFlight` 1 it waits for every
        // pose as it is submitted, the sequential baseline.
        // A runner followed through the whole video comes out on every frame, past the lines too.
        var gate = StartEndGate<CroppedFrame>(region: followed == nil ? config.regionOfInterest : nil)
        let poseWorker = PoseWorker(estimator: poseEstimator, decoder: decoder, spec: modelSpec)
        let window = InFlightWindow<FrameTicket, PoseWorker.Output?>(capacity: config.maxInFlight - 1)

        /// Emit a frame back from the window; one without an output had no runner box.
        func emit(_ finished: (ticket: FrameTicket, value: PoseWorker.Output?)) {
            let (ticket, output) = finished
            if let output {
                timer.record(.poseInference, ms: output.inferenceMs)
                timer.record(.postproc, ms: output.postprocMs)
                validPoseCount += 1
            }
            emittedPoseCount += 1
            onPose(RunnerPose(frameIndex: ticket.frameIndex, timestamp: ticket.timestamp,
                              bbox: ticket.box, joints: output?.joints ?? [], valid: output != nil,
                              bboxExtrapolated: ticket.extrapolated))
            rows.append(row(ticket, output, thermal: thermal))
        }

        /// S3–S5 for a frame whose box is settled, in frame order: crop it and pass it to the gate and
        /// the pose worker; `box` is `nil` when no runner was found.
        func process(_ frame: DecodedFrame, box: BBox?, extrapolated: Bool, detectMs: Double) async throws {
            guard !gate.hasEnded else { return }
            let frameSize = frame.frameSize
            guard let box else {
                poseCropTracker.reset()
                skippedByGate += 1
                DebugLog.mark("Pipeline: frame \(frame.frameIndex) skipped by gate")
                if gate.hasStarted {
                    let ticket = FrameTicket(frameIndex: frame.frameIndex, timestamp: frame.timestamp, box: nil,
                                             extrapolated: extrapolated, detectMs: detectMs, warpMs: 0)
                    if let finished = try await window.submit(ticket, { nil }) { emit(finished) }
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
            let warpMs = StageTimer.elapsedMs(since: w0)
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) warp end ms=\(Int(warpMs))")

            if followed == nil, !extrapolated { timer.record(.detect, ms: detectMs) }
            timer.record(.warp, ms: warpMs)

            // S4 + S5 — pose and decode on the pose worker, once the frame is known to come out.
            let cropped = CroppedFrame(
                ticket: FrameTicket(frameIndex: frame.frameIndex, timestamp: frame.timestamp, box: box,
                                    extrapolated: extrapolated, detectMs: detectMs, warpMs: warpMs),
                job: PoseWorker.Job(frameIndex: frame.frameIndex, crop: warp.crop, warp: warp.info)
            )
            for released in gate.admit(cropped, box: box) {
                let job = released.job
                if let finished = try await window.submit(released.ticket, { try await poseWorker.pose(job) }) {
                    emit(finished)
                }
            }
            if gate.hasEnded {
                tracker.reset()
                poseCropTracker.reset()
            }
        }

        typealias Candidate = (id: Int, detection: Detection)

        func detect(_ frame: DecodedFrame) async throws -> (detections: [Detection], ms: Double) {
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) detect begin")
            let dT0 = DispatchTime.now().uptimeNanoseconds
            let dets = try await detector.detect(frame.pixelBuffer, frameSize: frame.frameSize)
            let detectMs = Double(DispatchTime.now().uptimeNanoseconds - dT0) / 1_000_000
            DebugLog.mark("Pipeline: frame \(frame.frameIndex) detect end dets=\(dets.count) ms=\(Int(detectMs))")
            return (dets, detectMs)
        }

        /// Track the next frame's detections and pick the runner among the tracks.
        func pickRunner(_ dets: [Detection], frameSize: CGSize) -> Candidate? {
            let tracked: [ByteTracker.Track] = personTracker.update(
                dets.filter { $0.confidence >= config.detectorConf }
            )
            let tracks: [Candidate] = tracked
                .map { (id: $0.id, detection: Detection(box: $0.box.truncatedToPixels, confidence: $0.score)) }
                .filter { detector.qualifies($0.detection, config: config) }
            // Once past the start line the runner stays the same track; before it, and when
            // that track is gone, the rule that picked a detection picks a track.
            if gate.hasStarted, let same = tracks.first(where: { $0.id == runnerTrackID }) { return same }
            guard let picked = detector.pickRunner(
                tracks.map(\.detection),
                near: gate.hasStarted ? tracker.lastBox : nil,
                frameSize: frameSize,
                config: config,
                preferNearestStart: !gate.hasStarted
            ) else { return nil }
            return tracks.first(where: { $0.detection.box == picked.box })
        }

        let detectionGap = max(1, min(config.detectorCadence, config.trackerStalenessLimit))
        /// The runner of the last detection, found again no further on than the frames held.
        func isSameRunner(_ runner: Candidate?, in frame: DecodedFrame) -> Bool {
            guard let runner, runner.id == runnerTrackID, let last = tracker.lastFrame else { return false }
            return frame.frameIndex - last <= detectionGap
        }

        /// A detected frame: remember where the runner was and pass the frame on.
        func settle(_ frame: DecodedFrame, runner: Candidate?, detectMs: Double) async throws {
            if !isSameRunner(runner, in: frame) { tracker.reset() }
            if let runner {
                runnerTrackID = runner.id
                tracker.observe(box: runner.detection.box, frame: frame.frameIndex)
                detectionFrames += 1
            } else {
                poseCropTracker.reset()
            }
            try await process(frame, box: runner?.detection.box, extrapolated: false, detectMs: detectMs)
        }

        /// Go back to the first held frame and detect them all, as if none had been skipped.
        func detectHeld() async throws {
            guard let before = trackerBeforeHeld else { return }
            let frames = held
            held.removeAll()
            trackerBeforeHeld = nil
            personTracker = before
            for frame in frames {
                let (dets, detectMs) = try await detect(frame)
                try await settle(frame, runner: pickRunner(dets, frameSize: frame.frameSize), detectMs: detectMs)
            }
        }

        config.progressHandler?(.init(
            stage: .processing,
            currentFrame: 0,
            totalFrames: prescanResult.totalFrames,
            message: "Processing \(prescanResult.ranges.reduce(0) { $0 + $1.numFrames }) kept frames"
        ))

        do {
            try await VideoFrameReader.forEachFrame(
                url: url, in: prescanResult.ranges, times: prescanResult.frameTimes
            ) { frame in
                try Task.checkCancellation()
                guard !gate.hasEnded else { return }
                if emittedPoseCount == 0 || emittedPoseCount % 30 == 0 {
                    config.progressHandler?(.init(
                        stage: .processing,
                        currentFrame: frame.frameIndex,
                        totalFrames: prescanResult.totalFrames,
                        message: "Processing frame \(frame.frameIndex)"
                    ))
                }

                if let followed {
                    let box = followed[frame.frameIndex]
                    if box != nil { detectionFrames += 1 }
                    try await process(frame, box: box, extrapolated: false, detectMs: 0)
                    return
                }

                // S2 — detect, or hold the frame until the next detection. Only a locked runner past
                // the start line can go without one.
                if gate.hasStarted, tracker.isLocked, let last = tracker.lastFrame,
                   frame.frameIndex - last < detectionGap {
                    if held.isEmpty { trackerBeforeHeld = personTracker.copy() }
                    personTracker.advance()
                    held.append(frame)
                    return
                }

                let (dets, detectMs) = try await detect(frame)
                var runner = pickRunner(dets, frameSize: frame.frameSize)
                if !held.isEmpty {
                    if let runner, isSameRunner(runner, in: frame) {
                        for skipped in held {
                            let box = tracker.between(frame: skipped.frameIndex, next: (frame.frameIndex, runner.detection.box))
                            extrapolatedFrames += 1
                            try await process(skipped, box: box, extrapolated: true, detectMs: 0)
                        }
                        held.removeAll()
                        trackerBeforeHeld = nil
                    } else {
                        try await detectHeld()
                        runner = pickRunner(dets, frameSize: frame.frameSize)
                    }
                }
                try await settle(frame, runner: runner, detectMs: detectMs)
            }
            try await detectHeld()
            while let finished = try await window.next() { emit(finished) }
        } catch {
            // The sequential loop had posed and emitted every released frame before the one that
            // failed or was cancelled: finish the frames still in the worker and emit them, so
            // callers see the same poses, and no prediction runs on past this run.
            for finished in await window.settle() { emit(finished) }
            throw error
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

    /// Detects and tracks everyone in the prescan's ranges, then picks the runner (`RunnerTrackChoice`).
    private func wholeTrack(
        url: URL,
        prescan: PrescanFilter.Result,
        fps: Double
    ) async throws -> (boxes: [Int: BBox], detectMs: [Double]) {
        let personTracker = ByteTracker()
        var tracks: RunnerTrackChoice.Tracks = [:]
        var detectMs: [Double] = []
        try await VideoFrameReader.forEachFrame(url: url, in: prescan.ranges, times: prescan.frameTimes) { frame in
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
            frameCount: prescan.ranges.reduce(0) { $0 + $1.numFrames },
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

    private func row(_ ticket: FrameTicket, _ output: PoseWorker.Output?, thermal: ThermalSampler) -> PerFrameRow {
        PerFrameRow(
            frameIndex: ticket.frameIndex,
            timeSeconds: ticket.timestamp.seconds,
            valid: output != nil,
            bboxExtrapolated: ticket.extrapolated,
            decodeMs: 0, // S1 timing is folded into the stream; TODO(mac): expose per-frame decode
            detectMs: ticket.detectMs,
            warpMs: ticket.warpMs,
            hrnetMs: output?.inferenceMs ?? 0,
            postprocMs: output?.postprocMs ?? 0,
            thermalState: ThermalSampler.name(ProcessInfo.processInfo.thermalState),
            footprintMB: MemorySampler.footprintMB() ?? 0
        )
    }
}

/// What the frame loop knew about a frame when it was done with it.
private struct FrameTicket {
    var frameIndex: Int
    var timestamp: CMTime
    /// `nil` when no runner was found.
    var box: BBox?
    var extrapolated: Bool
    var detectMs: Double
    var warpMs: Double
}

/// A cropped frame, held by the start/end gate until it is known to come out.
private struct CroppedFrame {
    var ticket: FrameTicket
    var job: PoseWorker.Job
}
