import Foundation

/// Server's person tracker: Ultralytics 8.4.21 `BYTETracker` with the bytetrack.yaml Server uses
/// (runner-analysis-pipeline core/tracking/pass1.py: `model.track(..., conf=0.25,
/// tracker="bytetrack.yaml")`, created with frame_rate 30).
///
/// Each frame's person detections go in; the tracks matched in that frame come out, each with an
/// id that stays with the same person and a box from the track's Kalman filter (the prediction
/// pulled towards the detection), which is the box Server crops and reports. A person the
/// detector misses has no track in that frame; the track is kept for 30 frames and picked up again
/// with the same id.
///
/// The arithmetic follows Ultralytics: detection boxes and IoU in float32, the Kalman filter in
/// float64, assignment as lap.lapjv with `extend_cost` and `cost_limit` (solved exactly here).
/// ByteTrackerTests checks it against Ultralytics on recorded detections
/// (scripts/parity/dump_bytetrack_fixture.py).
final class ByteTracker {
    struct Track: Equatable, Sendable {
        var id: Int
        var box: BBox
        var score: Double
    }

    // bytetrack.yaml
    static let trackHighThreshold: Float = 0.25
    static let trackLowThreshold: Float = 0.1
    static let newTrackThreshold: Float = 0.25
    static let matchThreshold = 0.8
    /// `int(frame_rate / 30 * track_buffer)` with Ultralytics' fixed frame_rate 30.
    static let maxTimeLost = 30

    private var tracked: [STrack] = []
    private var lost: [STrack] = []
    private var removed: [STrack] = []
    private var frameID = 0
    private var nextID = 0

    init() {}

    /// `BYTETracker.update` for one frame; the activated tracked tracks in Ultralytics' order.
    func update(_ detections: [Detection]) -> [Track] {
        frameID += 1
        var activated: [STrack] = []
        var refound: [STrack] = []
        var newlyLost: [STrack] = []
        var newlyRemoved: [STrack] = []

        let scored = detections.map { (detection: $0, score: Float($0.confidence)) }
        let first = scored.filter { $0.score >= Self.trackHighThreshold }.map { STrack($0.detection, score: $0.score) }
        let second = scored
            .filter { $0.score > Self.trackLowThreshold && $0.score < Self.trackHighThreshold }
            .map { STrack($0.detection, score: $0.score) }

        let unconfirmed = tracked.filter { !$0.isActivated }
        let pool = Self.joint(tracked.filter(\.isActivated), lost)
        for track in pool { track.predict() }

        // First association: confident detections against every tracked and lost track.
        var assignment = Self.assign(Self.fusedDistances(pool, first), columns: first.count, threshold: Self.matchThreshold)
        for (t, d) in assignment.matches {
            let track = pool[t]
            if track.state == .tracked {
                track.update(first[d], frame: frameID)
                activated.append(track)
            } else {
                track.reactivate(first[d], frame: frameID)
                refound.append(track)
            }
        }
        // Second association: low-score detections against the still unmatched tracked tracks.
        let remaining = assignment.unmatchedRows.map { pool[$0] }.filter { $0.state == .tracked }
        let secondAssignment = Self.assign(Self.fusedDistances(remaining, second), columns: second.count, threshold: 0.5)
        for (t, d) in secondAssignment.matches {
            let track = remaining[t]
            if track.state == .tracked {
                track.update(second[d], frame: frameID)
                activated.append(track)
            } else {
                track.reactivate(second[d], frame: frameID)
                refound.append(track)
            }
        }
        for t in secondAssignment.unmatchedRows where remaining[t].state != .lost {
            remaining[t].state = .lost
            newlyLost.append(remaining[t])
        }
        // Tracks seen once so far, against the confident detections left over.
        let leftover = assignment.unmatchedColumns.map { first[$0] }
        assignment = Self.assign(Self.fusedDistances(unconfirmed, leftover), columns: leftover.count, threshold: 0.7)
        for (t, d) in assignment.matches {
            unconfirmed[t].update(leftover[d], frame: frameID)
            activated.append(unconfirmed[t])
        }
        for t in assignment.unmatchedRows {
            unconfirmed[t].state = .removed
            newlyRemoved.append(unconfirmed[t])
        }
        // New tracks.
        for d in assignment.unmatchedColumns {
            let track = leftover[d]
            guard !(track.score < Self.newTrackThreshold) else { continue }
            nextID += 1
            track.activate(id: nextID, frame: frameID)
            activated.append(track)
        }
        for track in lost where frameID - track.frameID > Self.maxTimeLost {
            track.state = .removed
            newlyRemoved.append(track)
        }

        tracked = tracked.filter { $0.state == .tracked }
        tracked = Self.joint(tracked, activated)
        tracked = Self.joint(tracked, refound)
        lost = Self.subtract(lost, tracked)
        lost.append(contentsOf: newlyLost)
        lost = Self.subtract(lost, removed)
        (tracked, lost) = Self.removeDuplicates(tracked, lost)
        removed.append(contentsOf: newlyRemoved)
        if removed.count > 1000 { removed = Array(removed.suffix(1000)) }

        return tracked.filter(\.isActivated).map { track in
            let box = track.xyxy
            return Track(
                id: track.id,
                box: BBox(x1: Double(box[0]), y1: Double(box[1]), x2: Double(box[2]), y2: Double(box[3])),
                score: Double(track.score)
            )
        }
    }

    /// A frame the detector did not look at: every track moves on by one frame, so the next
    /// `update` matches against where people are by then. Not in Ultralytics, which sees every frame.
    func advance() {
        frameID += 1
        for track in Self.joint(tracked, lost) { track.predict() }
    }

    /// This tracker as it is now, to go back to after trying frames on the original.
    func copy() -> ByteTracker {
        let copy = ByteTracker()
        copy.tracked = tracked.map { $0.copy() }
        copy.lost = lost.map { $0.copy() }
        copy.removed = removed
        copy.frameID = frameID
        copy.nextID = nextID
        return copy
    }

    // MARK: Lists (joint_stracks, sub_stracks, remove_duplicate_stracks)

    private static func joint(_ a: [STrack], _ b: [STrack]) -> [STrack] {
        var seen = Set(a.map(\.id))
        var result = a
        for track in b where !seen.contains(track.id) {
            seen.insert(track.id)
            result.append(track)
        }
        return result
    }

    private static func subtract(_ a: [STrack], _ b: [STrack]) -> [STrack] {
        let ids = Set(b.map(\.id))
        return a.filter { !ids.contains($0.id) }
    }

    private static func removeDuplicates(_ a: [STrack], _ b: [STrack]) -> ([STrack], [STrack]) {
        let distances = iouDistances(a, b)
        var dropA = Set<Int>(), dropB = Set<Int>()
        for p in a.indices {
            for q in b.indices where distances[p][q] < 0.15 {
                if a[p].frameID - a[p].startFrame > b[q].frameID - b[q].startFrame {
                    dropB.insert(q)
                } else {
                    dropA.insert(p)
                }
            }
        }
        return (
            a.indices.filter { !dropA.contains($0) }.map { a[$0] },
            b.indices.filter { !dropB.contains($0) }.map { b[$0] }
        )
    }

    // MARK: Matching (matching.py)

    /// `iou_distance`: 1 - IoU of the float32 xyxy boxes (`bbox_ioa(..., iou=True)`, eps 1e-7).
    private static func iouDistances(_ a: [STrack], _ b: [STrack]) -> [[Float]] {
        let boxesA = a.map(\.xyxy), boxesB = b.map(\.xyxy)
        return boxesA.map { p in
            boxesB.map { q in
                let w = max(min(p[2], q[2]) - max(p[0], q[0]), 0)
                let h = max(min(p[3], q[3]) - max(p[1], q[1]), 0)
                let inter = w * h
                let area = (q[2] - q[0]) * (q[3] - q[1]) + (p[2] - p[0]) * (p[3] - p[1]) - inter
                return 1 - inter / (area + Float(1e-7))
            }
        }
    }

    /// `iou_distance` then `fuse_score`: 1 - IoU x detection score.
    private static func fusedDistances(_ tracks: [STrack], _ detections: [STrack]) -> [[Float]] {
        iouDistances(tracks, detections).map { row in
            zip(row, detections).map { 1 - (1 - $0) * $1.score }
        }
    }

    struct Assignment {
        var matches: [(Int, Int)]
        var unmatchedRows: [Int]
        var unmatchedColumns: [Int]
    }

    /// `linear_assignment` with lap.lapjv(extend_cost=True, cost_limit=threshold): the least-cost
    /// assignment of the (rows + columns) square matrix where leaving a row or a column unmatched
    /// costs threshold / 2. `columns` is given because a matrix without rows has lost it.
    static func assign(_ cost: [[Float]], columns: Int, threshold: Double) -> Assignment {
        let rows = cost.count
        guard rows > 0, columns > 0 else {
            return Assignment(matches: [], unmatchedRows: Array(0..<rows), unmatchedColumns: Array(0..<columns))
        }
        let n = rows + columns
        var extended = [[Double]](repeating: [Double](repeating: threshold / 2, count: n), count: n)
        for r in 0..<rows { for c in 0..<columns { extended[r][c] = Double(cost[r][c]) } }
        for r in rows..<n { for c in columns..<n { extended[r][c] = 0 } }
        let columnOfRow = hungarian(extended)
        var matches: [(Int, Int)] = []
        var matchedColumns = Set<Int>()
        var unmatchedRows: [Int] = []
        for r in 0..<rows {
            let c = columnOfRow[r]
            if c < columns {
                matches.append((r, c))
                matchedColumns.insert(c)
            } else {
                unmatchedRows.append(r)
            }
        }
        return Assignment(
            matches: matches,
            unmatchedRows: unmatchedRows,
            unmatchedColumns: (0..<columns).filter { !matchedColumns.contains($0) }
        )
    }

    /// Least-cost perfect assignment of a square matrix (Kuhn-Munkres with potentials).
    private static func hungarian(_ cost: [[Double]]) -> [Int] {
        let n = cost.count
        var u = [Double](repeating: 0, count: n + 1), v = [Double](repeating: 0, count: n + 1)
        var rowOfColumn = [Int](repeating: 0, count: n + 1), way = [Int](repeating: 0, count: n + 1)
        for i in 1...n {
            rowOfColumn[0] = i
            var j0 = 0
            var minimum = [Double](repeating: .infinity, count: n + 1)
            var used = [Bool](repeating: false, count: n + 1)
            repeat {
                used[j0] = true
                let i0 = rowOfColumn[j0]
                var delta = Double.infinity
                var j1 = 0
                for j in 1...n where !used[j] {
                    let current = cost[i0 - 1][j - 1] - u[i0] - v[j]
                    if current < minimum[j] { minimum[j] = current; way[j] = j0 }
                    if minimum[j] < delta { delta = minimum[j]; j1 = j }
                }
                for j in 0...n {
                    if used[j] { u[rowOfColumn[j]] += delta; v[j] -= delta } else { minimum[j] -= delta }
                }
                j0 = j1
            } while rowOfColumn[j0] != 0
            repeat {
                let j1 = way[j0]
                rowOfColumn[j0] = rowOfColumn[j1]
                j0 = j1
            } while j0 != 0
        }
        var columnOfRow = [Int](repeating: 0, count: n)
        for j in 1...n where rowOfColumn[j] > 0 { columnOfRow[rowOfColumn[j] - 1] = j - 1 }
        return columnOfRow
    }
}

// MARK: - STrack and its Kalman filter (byte_tracker.py, kalman_filter.py KalmanFilterXYAH)

private enum TrackState { case new, tracked, lost, removed }

private final class STrack {
    /// The detection's box as Ultralytics holds it: float32 top-left x, y, width, height.
    let detectionTLWH: [Float]
    var score: Float
    var id = 0
    var state = TrackState.new
    var isActivated = false
    var frameID = 0
    var startFrame = 0
    /// x, y (centre), aspect, height and their velocities; nil until activated.
    var mean: [Double]?
    var covariance: [Double] = []

    init(_ detection: Detection, score: Float) {
        // Results.boxes.xywh (torch float32), then xywh2ltwh in float32.
        let x1 = Float(detection.box.x1), y1 = Float(detection.box.y1)
        let x2 = Float(detection.box.x2), y2 = Float(detection.box.y2)
        let cx = (x1 + x2) / 2, cy = (y1 + y2) / 2, w = x2 - x1, h = y2 - y1
        detectionTLWH = [cx - w / 2, cy - h / 2, w, h]
        self.score = score
    }

    private init(copying other: STrack) {
        detectionTLWH = other.detectionTLWH
        score = other.score
        id = other.id
        state = other.state
        isActivated = other.isActivated
        frameID = other.frameID
        startFrame = other.startFrame
        mean = other.mean
        covariance = other.covariance
    }

    func copy() -> STrack { STrack(copying: self) }

    /// `tlwh`: from the Kalman mean once there is one.
    var tlwh: [Double] {
        guard let mean else { return detectionTLWH.map(Double.init) }
        let w = mean[2] * mean[3], h = mean[3]
        return [mean[0] - w / 2, mean[1] - h / 2, w, h]
    }

    /// `xyxy` as the float32 arrays IoU and the results see.
    var xyxy: [Float] {
        if mean == nil {
            let t = detectionTLWH
            return [t[0], t[1], t[0] + t[2], t[1] + t[3]]
        }
        let t = tlwh
        return [Float(t[0]), Float(t[1]), Float(t[0] + t[2]), Float(t[1] + t[3])]
    }

    /// `tlwh_to_xyah` of the detection, in float32.
    var measurement: [Double] {
        let t = detectionTLWH
        return [t[0] + t[2] / 2, t[1] + t[3] / 2, t[2] / t[3], t[3]].map(Double.init)
    }

    func activate(id: Int, frame: Int) {
        self.id = id
        let z = measurement
        let h = Float(z[3])
        let position = Double(Float(2 * Kalman.positionWeight) * h)
        let velocity = Double(Float(10 * Kalman.velocityWeight) * h)
        mean = z + [0, 0, 0, 0]
        covariance = Kalman.diagonal([position, position, 1e-2, position, velocity, velocity, 1e-5, velocity].map { $0 * $0 })
        state = .tracked
        isActivated = frame == 1
        frameID = frame
        startFrame = frame
    }

    func predict() {
        guard var mean else { return }
        if state != .tracked { mean[7] = 0 }
        (self.mean, covariance) = Kalman.predict(mean, covariance)
    }

    func update(_ detection: STrack, frame: Int) {
        frameID = frame
        (mean, covariance) = Kalman.update(mean!, covariance, detection.measurement)
        state = .tracked
        isActivated = true
        score = detection.score
    }

    func reactivate(_ detection: STrack, frame: Int) {
        (mean, covariance) = Kalman.update(mean!, covariance, detection.measurement)
        state = .tracked
        isActivated = true
        frameID = frame
        score = detection.score
    }
}

/// KalmanFilterXYAH: constant velocity in x, y, aspect, height; noise scaled by the height.
private enum Kalman {
    static let positionWeight = 1.0 / 20
    static let velocityWeight = 1.0 / 160

    static func diagonal(_ values: [Double]) -> [Double] {
        var matrix = [Double](repeating: 0, count: values.count * values.count)
        for (i, value) in values.enumerated() { matrix[i * values.count + i] = value }
        return matrix
    }

    static func predict(_ mean: [Double], _ covariance: [Double]) -> ([Double], [Double]) {
        let h = mean[3]
        let p = positionWeight * h, v = velocityWeight * h
        let noise = [p, p, 1e-2, p, v, v, 1e-5, v].map { $0 * $0 }
        var next = mean
        for i in 0..<4 { next[i] = mean[i] + mean[i + 4] }
        // F P F^T with F = [[I, I], [0, I]].
        var predicted = [Double](repeating: 0, count: 64)
        for r in 0..<8 {
            for c in 0..<8 {
                var value = covariance[r * 8 + c]
                if r < 4 { value += covariance[(r + 4) * 8 + c] }
                if c < 4 { value += covariance[r * 8 + c + 4] }
                if r < 4 && c < 4 { value += covariance[(r + 4) * 8 + c + 4] }
                predicted[r * 8 + c] = value + (r == c ? noise[r] : 0)
            }
        }
        return (next, predicted)
    }

    static func update(_ mean: [Double], _ covariance: [Double], _ measurement: [Double]) -> ([Double], [Double]) {
        let h = mean[3]
        let p = positionWeight * h
        let noise = [p, p, 1e-1, p].map { $0 * $0 }
        // S = H P H^T + R (the top-left 4 x 4), PHt = P H^T (8 x 4).
        var s = [Double](repeating: 0, count: 16)
        for r in 0..<4 { for c in 0..<4 { s[r * 4 + c] = covariance[r * 8 + c] + (r == c ? noise[r] : 0) } }
        var pht = [Double](repeating: 0, count: 32)
        for r in 0..<8 { for c in 0..<4 { pht[r * 4 + c] = covariance[r * 8 + c] } }
        // K = PHt S^-1 through the Cholesky factor of S (scipy cho_factor / cho_solve).
        let l = cholesky(s)
        var gain = [Double](repeating: 0, count: 32)
        for r in 0..<8 {
            let row = solveCholesky(l, Array(pht[(r * 4)..<(r * 4 + 4)]))
            for c in 0..<4 { gain[r * 4 + c] = row[c] }
        }
        let innovation = (0..<4).map { measurement[$0] - mean[$0] }
        var next = mean
        for r in 0..<8 { for c in 0..<4 { next[r] += innovation[c] * gain[r * 4 + c] } }
        // P - K S K^T.
        var ks = [Double](repeating: 0, count: 32)
        for r in 0..<8 { for c in 0..<4 { for k in 0..<4 { ks[r * 4 + c] += gain[r * 4 + k] * s[k * 4 + c] } } }
        var updated = covariance
        for r in 0..<8 {
            for c in 0..<8 {
                var value = 0.0
                for k in 0..<4 { value += ks[r * 4 + k] * gain[c * 4 + k] }
                updated[r * 8 + c] -= value
            }
        }
        return (next, updated)
    }

    static func cholesky(_ a: [Double]) -> [Double] {
        var l = [Double](repeating: 0, count: 16)
        for i in 0..<4 {
            for j in 0...i {
                var sum = a[i * 4 + j]
                for k in 0..<j { sum -= l[i * 4 + k] * l[j * 4 + k] }
                l[i * 4 + j] = i == j ? sum.squareRoot() : sum / l[j * 4 + j]
            }
        }
        return l
    }

    /// x with L L^T x = b.
    static func solveCholesky(_ l: [Double], _ b: [Double]) -> [Double] {
        var y = b
        for i in 0..<4 {
            for k in 0..<i { y[i] -= l[i * 4 + k] * y[k] }
            y[i] /= l[i * 4 + i]
        }
        var x = y
        for i in stride(from: 3, through: 0, by: -1) {
            for k in (i + 1)..<4 { x[i] -= l[k * 4 + i] * x[k] }
            x[i] /= l[i * 4 + i]
        }
        return x
    }
}
