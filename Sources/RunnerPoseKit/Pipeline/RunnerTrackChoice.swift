import Foundation

/// Which of the people tracked in a video is the runner, judged on their whole tracks: Server's
/// two-pass choice (runner-analysis-pipeline core/tracking `merge_track_handovers`,
/// `orient_cameras_along_run`, `score_and_select_runners`, `stitch_target_id`).
///
/// A camera without start and end lines, such as a long jump's pit camera, cannot tell the runner
/// from their place at the start: there the first or tallest person is often a coach or a judge
/// beside the pit. Parity: `RunnerTrackChoiceTests`.
struct RunnerTrackChoice {
    /// Everyone tracked on each frame, boxes in whole pixels.
    typealias Tracks = [Int: [(id: Int, box: BBox)]]

    let fps: Double
    /// Frames looked at, with or without anyone on them.
    let frameCount: Int
    /// The marked stretch as clicked; the runner may cross it either way.
    let region: RunnerRegionOfInterest?

    /// The runner's box on every frame where they were found, also outside the marked stretch.
    /// Empty when no one was tracked on it.
    func runnerBoxes(in tracks: Tracks) -> [Int: BBox] {
        var cache = tracks
        mergeHandovers(&cache)
        guard let runner = bestTrack(in: cache) else { return [:] }
        stitchGaps(of: runner, in: &cache)
        return cache.compactMapValues { people in people.first { $0.id == runner }?.box }
    }

    // MARK: - One person whose track id changed (stitch.py)

    private static let maxDistance = 100.0
    private static let maxSizeRatio = 1.5
    private static let sizeRatioPenalty = 50.0
    private static let overlapFrames = 3
    private static let velocityFrames = 5

    /// Longest tracker drop-out still treated as the same person: about 0.2 s, 5...15 frames.
    private var maxGap: Int { max(5, min(15, Int((fps * 0.2).rounded(.toNearestOrEven)))) }

    private struct Profile {
        var x, y, height: Double

        init(_ box: BBox) {
            x = (box.x1 + box.x2) / 2
            y = (box.y1 + box.y2) / 2
            height = box.y2 - box.y1
        }

        /// This profile moved on by `scale` times the way from `other` to it; its own height.
        func extrapolated(from other: Profile, scale: Double) -> Profile {
            var moved = self
            moved.x += (x - other.x) * scale
            moved.y += (y - other.y) * scale
            return moved
        }

        func interpolated(to other: Profile, ratio: Double) -> Profile {
            var between = self
            between.x += ratio * (other.x - x)
            between.y += ratio * (other.y - y)
            between.height += ratio * (other.height - height)
            return between
        }

        /// Distance and size difference from the expected profile, lower is closer; nil when too
        /// far away or too different in size.
        func mismatch(from expected: Profile) -> Double? {
            let distance = ((x - expected.x) * (x - expected.x) + (y - expected.y) * (y - expected.y)).squareRoot()
            let sizeRatio = max(height, expected.height) / max(min(height, expected.height), 1)
            guard distance <= RunnerTrackChoice.maxDistance, sizeRatio <= RunnerTrackChoice.maxSizeRatio else {
                return nil
            }
            return distance + RunnerTrackChoice.sizeRatioPenalty * (sizeRatio - 1)
        }
    }

    private func profile(of id: Int, at frame: Int, in cache: Tracks) -> Profile {
        Profile(cache[frame]!.first { $0.id == id }!.box)
    }

    /// Gives a track that starts where another ends that one's id, before anyone is scored: a
    /// runner in several pieces would lose to a bystander who is in view all the time.
    private func mergeHandovers(_ cache: inout Tracks) {
        var frames: [Int: [Int]] = [:]
        for (frame, people) in cache {
            for person in people { frames[person.id, default: []].append(frame) }
        }
        frames = frames.mapValues { $0.sorted() }

        var pairs: [(mismatch: Double, earlier: Int, later: Int)] = []
        for earlier in frames.keys {
            pairs += continuations(of: earlier, frames: frames, in: cache)
        }
        pairs.sort { ($0.mismatch, $0.earlier, $0.later) < ($1.mismatch, $1.earlier, $1.later) }
        var successor: [Int: Int] = [:]
        var predecessor: [Int: Int] = [:]
        for pair in pairs where successor[pair.earlier] == nil && predecessor[pair.later] == nil {
            successor[pair.earlier] = pair.later
            predecessor[pair.later] = pair.earlier
        }
        for head in frames.keys where predecessor[head] == nil {
            var current = head
            while let later = successor[current] {
                let lastFrame = frames[current]!.last!
                for frame in frames[later]! where frame > lastFrame {
                    cache[frame] = cache[frame]!.map { $0.id == later ? (head, $0.box) : $0 }
                }
                current = later
            }
        }
    }

    /// The tracks born around the end of track `id`, near where it was heading.
    private func continuations(
        of id: Int,
        frames: [Int: [Int]],
        in cache: Tracks
    ) -> [(mismatch: Double, earlier: Int, later: Int)] {
        let own = frames[id]!
        let edge = own.last!
        let reference = own.suffix(Self.velocityFrames).first!
        return frames.compactMap { later, laterFrames in
            let joint = laterFrames[0]
            guard later != id, laterFrames.last! > edge,
                  (-Self.overlapFrames...maxGap).contains(joint - edge) else { return nil }
            let expected: Profile
            if joint <= edge, own.contains(joint) {
                expected = profile(of: id, at: joint, in: cache)
            } else if edge == reference {
                expected = profile(of: id, at: edge, in: cache)
            } else {
                expected = profile(of: id, at: edge, in: cache).extrapolated(
                    from: profile(of: id, at: reference, in: cache),
                    scale: Double(joint - edge) / Double(edge - reference)
                )
            }
            return profile(of: later, at: joint, in: cache).mismatch(from: expected).map { ($0, id, later) }
        }
    }

    /// Fills short gaps in the runner's track with whoever is where the runner should be.
    private func stitchGaps(of runner: Int, in cache: inout Tracks) {
        let own = cache.filter { $0.value.contains { $0.id == runner } }.keys.sorted()
        for (start, end) in zip(own, own.dropFirst()) where (1...maxGap).contains(end - start - 1) {
            let first = profile(of: runner, at: start, in: cache)
            let last = profile(of: runner, at: end, in: cache)
            for frame in (start + 1)..<end {
                guard var people = cache[frame] else { continue }
                let expected = first.interpolated(to: last, ratio: Double(frame - start) / Double(end - start))
                let closest = people.indices
                    .compactMap { index in
                        Profile(people[index].box).mismatch(from: expected).map { (mismatch: $0, index: index) }
                    }
                    .min { $0.mismatch < $1.mismatch }
                guard let closest else { continue }
                people[closest.index].id = runner
                cache[frame] = people
            }
        }
    }

    // MARK: - Scoring (scoring.py, run_direction.py)

    /// Default margin around the marked lane (`DEFAULT_LANE_MARGIN_PX`).
    private static let laneMargin = 80.0

    private struct Score {
        var id: Int
        var value: Double
        /// At least ten frames, some way covered, mostly in one direction.
        var movesLikeARunner: Bool
    }

    private func bestTrack(in cache: Tracks) -> Int? {
        // As pass 1 lists them: by frame, only on the marked stretch.
        var order: [Int] = []
        var rows: [Int: [BBox]] = [:]
        for frame in cache.keys.sorted() {
            for person in cache[frame]! where region?.contains(person.box) ?? true {
                if rows[person.id] == nil { order.append(person.id) }
                rows[person.id, default: []].append(person.box)
            }
        }
        func scores(along region: RunnerRegionOfInterest?) -> [Score] {
            order.map { score($0, boxes: rows[$0]!, region: region) }
        }
        func bestRunner(_ scores: [Score]) -> Double? {
            scores.filter(\.movesLikeARunner).map(\.value).max()
        }
        var candidates = scores(along: region)
        if let region {
            let reversed = scores(along: region.reversed)
            if let backward = bestRunner(reversed), backward > bestRunner(candidates) ?? -.infinity {
                candidates = reversed
            }
        }
        let runners = candidates.filter(\.movesLikeARunner)
        // the first of equals, as a stable sort leaves them
        return (runners.isEmpty ? candidates : runners)
            .reduce(nil) { (best: Score?, next) in best.map { $0.value >= next.value } == true ? best : next }?.id
    }

    private func score(_ id: Int, boxes: [BBox], region: RunnerRegionOfInterest?) -> Score {
        let coverage = Double(boxes.count) / Double(max(frameCount, 1))
        let progress: Double, monotonic: Double, startProximity: Double, onStretch: Double, laneProximity: Double
        if let region, let span = region.pixelSpan {
            let along = boxes.map { region.projection($0) ?? 0 }
            progress = min(1, (along.max()! - along.min()!) / span)
            monotonic = Self.shareOfSteps(along, <)
            startProximity = 1 / (1 + max(0, along[0]))
            onStretch = Double(along.filter { (0...span).contains($0) }.count) / Double(along.count)
            laneProximity = boxes.map { Self.laneProximity($0.bottomCenter, lane: region.points) }
                .reduce(0, +) / Double(boxes.count)
        } else {
            let centers = boxes.map(\.centerX)
            progress = min(1, (centers.max()! - centers.min()!) / 1920)
            monotonic = max(Self.shareOfSteps(centers, <), Self.shareOfSteps(centers, >))
            startProximity = 1
            onStretch = 1
            laneProximity = 1
        }
        let value = 0.10 * coverage + 0.10 * progress + 0.15 * monotonic + 0.10 * startProximity
            + 0.10 * onStretch + 0.45 * laneProximity
        func rounded(_ value: Double) -> Double { (value * 10_000).rounded(.toNearestOrEven) / 10_000 }
        return Score(
            id: id,
            value: rounded(value),
            movesLikeARunner: boxes.count >= 10 && rounded(progress) >= 0.3 && rounded(monotonic) >= 0.55
        )
    }

    private static func shareOfSteps(_ values: [Double], _ isForward: (Double, Double) -> Bool) -> Double {
        guard values.count > 1 else { return 0 }
        return Double(zip(values, values.dropFirst()).filter(isForward).count) / Double(values.count - 1)
    }

    /// 1 inside the lane, falling to 0 at the margin around it (`_point_track_area_proximity`).
    private static func laneProximity(_ point: RunnerRegionPoint, lane: [RunnerRegionPoint]) -> Double {
        var inside = false
        var nearest = Double.infinity
        for (a, b) in zip(lane, lane.dropFirst() + lane.prefix(1)) {
            if (a.y > point.y) != (b.y > point.y),
               point.x < (b.x - a.x) * (point.y - a.y) / (b.y - a.y) + a.x {
                inside.toggle()
            }
            let (dx, dy) = (b.x - a.x, b.y - a.y)
            let length = dx * dx + dy * dy
            let t = length > 0 ? max(0, min(1, ((point.x - a.x) * dx + (point.y - a.y) * dy) / length)) : 0
            nearest = min(nearest, hypot(point.x - a.x - t * dx, point.y - a.y - t * dy))
        }
        return inside ? 1 : max(0, 1 - nearest / laneMargin)
    }
}
