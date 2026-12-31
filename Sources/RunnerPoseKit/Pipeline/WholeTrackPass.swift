import CoreMedia
import Foundation

/// The frames of a video whose runner is known only at its end (`RunnerSelection.wholeTrack`), read once.
///
/// Everyone is detected and tracked; meanwhile the pose worker poses whoever looks like the runner so
/// far. With the whole video seen, `RunnerTrackChoice` picks the runner, and only the frames where
/// someone else was posed are read again. So the result is that of tracking the whole video first and
/// posing it after, whatever the guesses were.
///
/// The frames may come while the video is still being filmed (`LiveVideo`): nothing here depends on
/// what follows a frame until `finish`.
final class WholeTrackPass {
    struct Output {
        /// Every frame in order, without a pose where the runner was not found.
        var frames: [(ticket: FrameTicket, value: PoseWorker.Output?)] = []
        var detectMs: [Double] = []
    }

    private let config: Config
    private let cropWarp: CropWarp
    private let poseWorker: PoseWorker
    /// HRNet's crop follows the runner's box from frame to frame, so it can only be made once the
    /// runner is known.
    private let smoothsCrop: Bool

    private let people: PeopleTracker
    private var tracks: RunnerTrackChoice.Tracks = [:]
    private var tickets: [FrameTicket] = []
    private var firstSeen: [Int: BBox] = [:]
    private var poses: [Int: (ticket: FrameTicket, value: PoseWorker.Output)] = [:]
    private let window: InFlightWindow<FrameTicket, PoseWorker.Output>

    init(config: Config, detector: PersonDetector, cropWarp: CropWarp, poseWorker: PoseWorker, smoothsCrop: Bool) {
        self.config = config
        self.cropWarp = cropWarp
        self.poseWorker = poseWorker
        self.smoothsCrop = smoothsCrop
        people = PeopleTracker(config: config, detector: detector)
        window = InFlightWindow(capacity: config.maxInFlight - 1)
    }

    /// The next frame of the prescan's ranges.
    func add(_ frame: DecodedFrame) async throws {
        try await take(people.add(frame))
    }

    /// Every frame of `prescan.ranges` was added; `url` is where they can be read again.
    func finish(
        url: URL,
        prescan: PrescanFilter.Result,
        fps: Double,
        region: RunnerRegionOfInterest?
    ) async throws -> Output {
        try await take(people.finish())
        while let finished = try await window.next() { poses[finished.ticket.frameIndex] = finished }

        let choice = RunnerTrackChoice(
            fps: fps,
            frameCount: prescan.ranges.reduce(0) { $0 + $1.numFrames },
            region: region
        )
        let boxes = choice.runnerBoxes(in: tracks)
        let missing = boxes.filter { poses[$0.key]?.ticket.box != $0.value }
        DebugLog.mark(
            "Pipeline: whole tracks of \(firstSeen.count) people, the runner on \(boxes.count) frames, "
                + "\(missing.count) of them to read again"
        )
        if !missing.isEmpty {
            var smoothed = PoseCropBoxTracker()
            try await VideoFrameReader.forEachFrame(
                url: url, in: Self.ranges(of: missing.keys.sorted()), times: prescan.frameTimes
            ) { frame in
                guard let box = missing[frame.frameIndex] else { return smoothed.reset() }
                try await pose(frame, box: box, cropBox: !smoothsCrop ? box : smoothed.cropBox(
                    for: box, frame: frame.frameIndex, frameSize: frame.frameSize,
                    centerAlpha: config.poseCropCenterAlpha, shrinkRetention: config.poseCropShrinkRetention
                ))
            }
            while let finished = try await window.next() { poses[finished.ticket.frameIndex] = finished }
        }

        return Output(
            frames: tickets.map { ticket in
                var ticket = ticket
                ticket.box = boxes[ticket.frameIndex]
                let pose = ticket.box == nil ? nil : poses[ticket.frameIndex]
                ticket.warpMs = pose?.ticket.warpMs ?? 0
                return (ticket, pose?.value)
            },
            detectMs: people.detectMs
        )
    }

    /// For a caller that stops early: no prediction may run on past this run.
    func abandon() async {
        _ = await window.settle()
    }

    private func take(_ settled: [PeopleTracker.Settled]) async throws {
        for (frame, everyone, extrapolated, detectMs) in settled {
            tickets.append(FrameTicket(
                frameIndex: frame.frameIndex, timestamp: frame.timestamp, box: nil,
                extrapolated: extrapolated, detectMs: detectMs, warpMs: 0
            ))
            guard !everyone.isEmpty else { continue }
            tracks[frame.frameIndex] = everyone
            for person in everyone where firstSeen[person.id] == nil { firstSeen[person.id] = person.box }
            // The runner is the one who gets furthest; coaches and judges stay where they are.
            func travelled(_ person: (id: Int, box: BBox)) -> Double {
                abs(person.box.centerX - firstSeen[person.id]!.centerX)
            }
            if !smoothsCrop, let guess = everyone.max(by: { travelled($0) < travelled($1) }) {
                try await pose(frame, box: guess.box, cropBox: guess.box)
            }
        }
    }

    private func pose(_ frame: DecodedFrame, box: BBox, cropBox: BBox) async throws {
        let started = DispatchTime.now().uptimeNanoseconds
        let warp = try cropWarp.makeCrop(from: frame.pixelBuffer, box: cropBox, frameSize: frame.frameSize)
        let job = PoseWorker.Job(frameIndex: frame.frameIndex, crop: warp.crop, warp: warp.info)
        let ticket = FrameTicket(
            frameIndex: frame.frameIndex, timestamp: frame.timestamp, box: box, extrapolated: false,
            detectMs: 0, warpMs: StageTimer.elapsedMs(since: started)
        )
        let worker = poseWorker
        if let finished = try await window.submit(ticket, { try await worker.pose(job) }) {
            poses[finished.ticket.frameIndex] = finished
        }
    }

    /// Frames closer than this are read in one go: a reader starts at the key frame before its range.
    private static let readTogether = 30

    static func ranges(of frames: [Int]) -> [PrescanFilter.FrameRange] {
        var ranges: [PrescanFilter.FrameRange] = []
        for frame in frames {
            if let last = ranges.last, frame - last.endFrame <= readTogether {
                ranges[ranges.count - 1].endFrame = frame
            } else {
                ranges.append(.init(startFrame: frame, endFrame: frame))
            }
        }
        return ranges
    }
}

/// Tracks everyone in a video, detecting only every `Config.detectorCadence`-th frame while the same
/// people stay in view. The frames between wait for the next detection and get boxes between the two;
/// if someone came, left or got another id there, they are detected after all.
final class PeopleTracker {
    typealias People = [(id: Int, box: BBox)]
    /// A frame with everyone on it; `extrapolated`: without a detection of its own.
    typealias Settled = (frame: DecodedFrame, people: People, extrapolated: Bool, detectMs: Double)

    private(set) var detectMs: [Double] = []

    private let config: Config
    private let detector: PersonDetector
    private let gap: Int
    private var tracker = ByteTracker()
    private var last: (frame: Int, people: People)?
    /// Detections in a row, per person of the last detection.
    private var inARow: [Int: Int] = [:]
    private var held: [DecodedFrame] = []
    private var trackerBeforeHeld: ByteTracker?

    init(config: Config, detector: PersonDetector) {
        self.config = config
        self.detector = detector
        gap = max(1, min(config.detectorCadence, config.trackerStalenessLimit))
    }

    /// Takes the next frame; returns the frames whose people are now known, in order.
    func add(_ frame: DecodedFrame) async throws -> [Settled] {
        if let last, frame.frameIndex - last.frame < gap,
           last.people.allSatisfy({ inARow[$0.id]! >= BBoxTracker.detectionsToLock }) {
            if held.isEmpty { trackerBeforeHeld = tracker.copy() }
            tracker.advance()
            held.append(frame)
            return []
        }

        let (detections, ms) = try await detect(frame)
        var people = track(detections)
        var settled: [Settled] = []
        if !held.isEmpty {
            if let last, frame.frameIndex - last.frame <= gap,
               Set(last.people.map(\.id)) == Set(people.map(\.id)) {
                settled = held.map { ($0, Self.between(last, (frame.frameIndex, people), at: $0.frameIndex), true, 0) }
                held.removeAll()
            } else {
                settled = try await finish()
                people = track(detections)
            }
        }
        settled.append(settle(frame, people, ms))
        return settled
    }

    /// Detects the frames still waiting, as if none had been skipped.
    func finish() async throws -> [Settled] {
        guard !held.isEmpty, let before = trackerBeforeHeld else { return [] }
        let frames = held
        held.removeAll()
        tracker = before
        var settled: [Settled] = []
        for frame in frames {
            let (detections, ms) = try await detect(frame)
            settled.append(settle(frame, track(detections), ms))
        }
        return settled
    }

    private func detect(_ frame: DecodedFrame) async throws -> (detections: [Detection], ms: Double) {
        let started = DispatchTime.now().uptimeNanoseconds
        let detections = try await detector.detect(frame.pixelBuffer, frameSize: frame.frameSize)
        let ms = StageTimer.elapsedMs(since: started)
        detectMs.append(ms)
        return (detections.filter { $0.confidence >= config.detectorConf }, ms)
    }

    private func track(_ detections: [Detection]) -> People {
        tracker.update(detections)
            .map { (id: $0.id, box: $0.box.truncatedToPixels) }
            .filter { $0.box.height >= config.minBoxHeight }
    }

    private func settle(_ frame: DecodedFrame, _ people: People, _ ms: Double) -> Settled {
        inARow = Dictionary(uniqueKeysWithValues: people.map { ($0.id, (inARow[$0.id] ?? 0) + 1) })
        last = (frame.frameIndex, people)
        return (frame, people, false, ms)
    }

    /// Everyone at `frame`, on a straight line from one detection to the next.
    private static func between(
        _ a: (frame: Int, people: People), _ b: (frame: Int, people: People), at frame: Int
    ) -> People {
        a.people.compactMap { person in
            guard let next = b.people.first(where: { $0.id == person.id }) else { return nil }
            return (person.id, BBoxTracker.between((a.frame, person.box), (b.frame, next.box), at: frame))
        }
    }
}
