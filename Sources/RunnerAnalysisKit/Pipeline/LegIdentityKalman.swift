import Foundation

/// Server's leg identity (L/R) fix for one tracked runner: a switching Kalman filter with multiple
/// hypotheses, decoded offline, that decides per frame whether the whole leg, only the knee, or
/// only the lower leg (ankle, heel, toes) came out of the 2D model on the wrong side, and swaps it
/// back. Then a decoded knee-only run that leaves the legs less symmetric than the model's own
/// labels is undone.
///
/// Port of runner-analysis-pipeline `core/steps/leg_identity_kalman.py` (`correct_leg_identity`,
/// `swapfix`, `reject_asymmetric_swaps`), which Server runs on Mix B's output when the pose model
/// spec sets `server.leg_identity_kalman_enabled`. Mix B puts the feet on the wrong side for a
/// frame or two now and then (session 37d03be0, frame 26, just before a touchdown); without the
/// fix every stage after 2D sees the swapped feet.
///
/// Differences from Server, both outside the decoder:
/// - Server decodes the tracked stream in its crop coordinates and marks legs within a foot length
///   of the crop edge as unobserved. Local has no crop stream, so it uses the video frame, which
///   is the edge the check is meant for (where Server's crop is clamped).
/// - A frame Local has no joints for (a bridged miss) is unobserved; Server ran the model on it.
public enum LegIdentityKalman {
    /// Swaps the legs of each camera's runner back where the 2D model put them on the wrong side,
    /// when `pose2D.legIdentityKalmanEnabled` (the pose model spec asks for it); otherwise returns
    /// `pose2D` unchanged. Scores move with their joints. Run it on the tracked stretch, as Server
    /// runs it on its tracked stream. The decision for every frame is in
    /// `legIdentityKalmanCSV` of the result (Server's leg_identity_kalman.csv).
    public static func corrected(_ pose2D: Analysis2DResult, request: AnalysisRequest) -> Analysis2DResult {
        guard pose2D.legIdentityKalmanEnabled else { return pose2D }
        var result = pose2D
        var report = ["camera_index,source_frame,decoded,state,state_name,p_chosen,edge_unknown,limb_rejected"]
        for camera in request.cameras.sorted(by: { $0.cameraIndex < $1.cameraIndex }) {
            let indices = result.frames.indices
                .filter { result.frames[$0].cameraIndex == camera.cameraIndex }
                .sorted { result.frames[$0].sourceFrame < result.frames[$1].sourceFrame }
            guard let first = indices.first.map({ result.frames[$0].sourceFrame }),
                  let last = indices.last.map({ result.frames[$0].sourceFrame }) else { continue }
            var frameAt: [Int: Int] = [:]
            for index in indices where frameAt[result.frames[index].sourceFrame] == nil {
                frameAt[result.frames[index].sourceFrame] = index
            }
            let timeline = Array(first...last)
            let keypoints = timeline.map { sourceFrame -> [Point] in
                guard let index = frameAt[sourceFrame],
                      result.frames[index].joints.count >= jointCount else { return missingJoints }
                return result.frames[index].joints.prefix(jointCount).map { Point(x: $0.x, y: $0.y) }
            }
            let observed = keypoints.map { $0[0].x.isFinite || $0[11].x.isFinite }
            let size = displayedSize(camera.video)
            var outcome: Outcome?
            if let boxes = filledBoxes(timeline.map { frameAt[$0].flatMap { result.frames[$0].bbox } }),
               decodable(keypoints, boxes: boxes, width: size.width, height: size.height) {
                let fix = swapfix(keypoints, boxes: boxes, width: size.width, height: size.height)
                let unknown = zip(fix.unknown, observed).map { $0 || !$1 }
                let checked = rejectAsymmetricSwaps(keypoints, state: fix.state, unknown: unknown)
                outcome = Outcome(state: checked.state, pChosen: fix.pChosen, unknown: unknown, rejected: checked.rejected)
            }
            for (t, sourceFrame) in timeline.enumerated() {
                let state = outcome?.state[t] ?? 0
                if state != 0, let index = frameAt[sourceFrame], result.frames[index].joints.count >= jointCount {
                    for (a, b) in pairs[state] { result.frames[index].joints.swapAt(a, b) }
                }
                let pChosen = outcome.map { $0.pChosen[t].isFinite ? String(format: "%.4f", $0.pChosen[t]) : "" } ?? ""
                let rejected = outcome?.rejected[t] ?? 0
                report.append([
                    "\(camera.cameraIndex)", "\(sourceFrame)", outcome == nil ? "0" : "1", "\(state)",
                    stateNames[state], pChosen, (outcome?.unknown[t] ?? false) ? "1" : "0",
                    rejected == 0 ? "" : stateNames[rejected],
                ].joined(separator: ","))
            }
        }
        result.legIdentityKalmanCSV = Data((report.joined(separator: "\n") + "\n").utf8)
        return result
    }

    static let stateNames = ["none", "whole_leg", "knee_only", "lower_leg_only"]
}

// MARK: - Server's decoder (swapfix), in Server's terms

extension LegIdentityKalman {
    struct Point: Equatable {
        var x: Double
        var y: Double
    }

    struct Box {
        var x1: Double, y1: Double, x2: Double, y2: Double
    }

    struct Prior {
        var p01: Double
        var pi: Double
        var a: Double
        var b: Double
        var wU: Double
        var split: [Double]
    }

    struct Fix {
        var state: [Int]
        var unknown: [Bool]
        var pChosen: [Double]
        var noiseR: [Double]
        var noiseQ: [Double]
    }

    struct Outcome {
        var state: [Int]
        var pChosen: [Double]
        var unknown: [Bool]
        var rejected: [Int]
    }

    static let jointCount = 23
    static let missingJoints = Array(repeating: Point(x: .nan, y: .nan), count: jointCount)
    /// Mix B's model-level outlier rate per joint kind [knee, ankle, heel, toe] (Server EPS_MIXB).
    static let epsMixB: [Double] = [0.00277, 0.00173, 0.00277, 0.00277]
    /// Server PRIOR_MIXB.
    static let priorMixB = Prior(p01: 0.00726, pi: 0.00722, a: 1, b: 7, wU: 0.125, split: [2.0 / 9, 5.0 / 9, 2.0 / 9])
    /// [left/right][knee, ankle, heel, big toe] (Server LEG_IDX).
    static let legIndex = [[13, 15, 19, 17], [14, 16, 22, 20]]
    static let logUniform1D = -log(2.0)
    static let logUniform2D = 2 * logUniform1D
    /// (knee swapped, lower leg swapped) for state 0 none, 1 whole leg, 2 knee only, 3 lower leg only.
    static let states: [(knee: Bool, lower: Bool)] = [(false, false), (true, true), (true, false), (false, true)]
    static let pairs: [[(Int, Int)]] = [
        [],
        [(11, 12), (13, 14), (15, 16), (17, 20), (18, 21), (19, 22)],
        [(13, 14)],
        [(15, 16), (17, 20), (18, 21), (19, 22)],
    ]

    /// Features of one frame: 16 values, index (side * 4 + joint) * 2 + coordinate.
    typealias Features = [[Double]]

    static func displayedSize(_ video: AnalysisVideo) -> (width: Double, height: Double) {
        let quarterTurned = (video.rotationDegrees / 90).isMultiple(of: 2) == false
        return quarterTurned
            ? (Double(video.height), Double(video.width))
            : (Double(video.width), Double(video.height))
    }

    /// Server `_bboxes_from_csv`: a frame without a box takes the box of the nearest frame before
    /// it (after it at the start). Nil when no frame has one.
    static func filledBoxes(_ boxes: [Pose2DBoundingBox?]) -> [Box]? {
        guard let firstListed = boxes.firstIndex(where: { $0 != nil }) else { return nil }
        var current = boxes[firstListed]!
        return boxes.map { box in
            if let box { current = box }
            return Box(x1: current.x1, y1: current.y1, x2: current.x2, y2: current.y2)
        }
    }

    static func features(_ keypoints: [[Point]], heightScale hs: Double) -> Features {
        keypoints.map { joints in
            let hipX = (joints[11].x + joints[12].x) / 2
            let hipY = (joints[11].y + joints[12].y) / 2
            var values = [Double](repeating: 0, count: 16)
            for side in 0..<2 {
                for joint in 0..<4 {
                    let point = joints[legIndex[side][joint]]
                    values[(side * 4 + joint) * 2] = (point.x - hipX) / hs
                    values[(side * 4 + joint) * 2 + 1] = (point.y - hipY) / hs
                }
            }
            return values
        }
    }

    static func groupSwap(_ frame: [Double], state: Int) -> [Double] {
        let (knee, lower) = states[state]
        var out = frame
        for joint in 0..<4 where joint == 0 ? knee : lower {
            for coordinate in 0..<2 {
                out[joint * 2 + coordinate] = frame[(4 + joint) * 2 + coordinate]
                out[(4 + joint) * 2 + coordinate] = frame[joint * 2 + coordinate]
            }
        }
        return out
    }

    /// Server `edge_mask`: legs within `margin` box heights of the image edge, or a box touching it.
    static func edgeMask(_ keypoints: [[Point]], boxes: [Box], width: Double, height: Double, margin: Double = 0.16) -> [Bool] {
        zip(keypoints, boxes).map { joints, box in
            let boxHeight = box.y2 - box.y1
            var distance = Double.infinity
            for joint in 11...16 {
                let point = joints[joint]
                let nearest = nanMinimum([point.x, width - point.x, point.y, height - point.y])
                distance = nanMinimum([distance, nearest])
            }
            let touches = box.x1 <= 0 || box.x2 >= width - 1 || box.y1 <= 0 || box.y2 >= height - 1
            return distance < margin * boxHeight || touches
        }
    }

    /// Server `_decodable`: at least five frame-to-frame steps with every leg feature observed.
    static func decodable(_ keypoints: [[Point]], boxes: [Box], width: Double, height: Double) -> Bool {
        let hs = median(boxes.map { $0.y2 - $0.y1 })
        guard hs > 0 else { return false }
        let a0 = maskedFeatures(keypoints, boxes: boxes, width: width, height: height, hs: hs)
        guard a0.count >= 2 else { return false }
        var steps = 0
        for t in 1..<a0.count where (0..<16).allSatisfy({ (a0[t][$0] - a0[t - 1][$0]).isFinite }) {
            steps += 1
        }
        return steps >= 5
    }

    static func maskedFeatures(_ keypoints: [[Point]], boxes: [Box], width: Double, height: Double, hs: Double) -> Features {
        let unknown = edgeMask(keypoints, boxes: boxes, width: width, height: height)
        return zip(features(keypoints, heightScale: hs), unknown).map { values, cut in
            cut ? [Double](repeating: .nan, count: 16) : values
        }
    }

    /// Server `swapfix` with Mix B's prior and outlier rates, two noise rounds, beam 32.
    static func swapfix(
        _ keypoints: [[Point]],
        boxes: [Box],
        width: Double,
        height: Double,
        prior: Prior = priorMixB,
        eps: [Double] = epsMixB,
        rounds: Int = 2,
        beam: Int = 32
    ) -> Fix {
        let hs = median(boxes.map { $0.y2 - $0.y1 })
        let unknown = edgeMask(keypoints, boxes: boxes, width: width, height: height)
        let a0 = zip(features(keypoints, heightScale: hs), unknown).map { values, cut in
            cut ? [Double](repeating: .nan, count: 16) : values
        }
        let v0 = velocityPrior(a0)
        var state = [Int](repeating: 0, count: keypoints.count)
        var marginals: [[Double]] = []
        var noise = (r: [Double](), q: [Double]())
        for _ in 0..<rounds {
            let fixed = zip(a0, state).map { groupSwap($0, state: $1) }
            noise = estimateNoise(fixed, v0: v0, eps: eps)
            (state, marginals) = decode(a0, r: noise.r, q: noise.q, eps: eps, v0: v0, prior: prior, beam: beam)
        }
        let pChosen = state.indices.map { marginals[$0][state[$0]] }
        return Fix(state: state, unknown: unknown, pChosen: pChosen, noiseR: noise.r, noiseQ: noise.q)
    }

    // MARK: Noise: maximum likelihood

    static func robustVariance(_ values: [Double]) -> Double {
        let finite = values.filter(\.isFinite)
        guard finite.count >= 5 else { return .nan }
        let center = median(finite)
        let mad = 1.4826 * median(finite.map { abs($0 - center) })
        return mad * mad
    }

    /// Server `velocity_prior`: per joint kind and axis (index joint * 2 + axis), the robust
    /// variance of frame-to-frame differences, both legs together.
    static func velocityPrior(_ a: Features) -> [Double] {
        var out = [Double](repeating: .nan, count: 8)
        for joint in 0..<4 {
            for axis in 0..<2 {
                var differences: [Double] = []
                for t in 1..<max(1, a.count) {
                    for side in 0..<2 {
                        let index = (side * 4 + joint) * 2 + axis
                        differences.append(a[t][index] - a[t - 1][index])
                    }
                }
                out[joint * 2 + axis] = robustVariance(differences)
            }
        }
        let fallback = median(out.filter { !$0.isNaN })
        return out.map { $0.isFinite ? $0 : fallback }
    }

    /// Server `estimate_noise`: maximum-likelihood R and q (variances) per joint kind and axis.
    static func estimateNoise(_ a: Features, v0: [Double], eps: [Double]) -> (r: [Double], q: [Double]) {
        var r = [Double](repeating: 0, count: 8)
        var q = [Double](repeating: 0, count: 8)
        for joint in 0..<4 {
            for axis in 0..<2 {
                let series = a.map { [$0[joint * 2 + axis], $0[(4 + joint) * 2 + axis]] }
                let best = maximumLikelihoodGrid(series, v0: v0[joint * 2 + axis], eps: eps[joint])
                r[joint * 2 + axis] = best.r
                q[joint * 2 + axis] = best.q
            }
        }
        return (r, q)
    }

    /// Server `_ml_grid`: a 15 x 15 log grid over the R and q standard deviations, moved out by 4x
    /// while the best point sits on an edge (at most six times), then refined once around it.
    static func maximumLikelihoodGrid(
        _ series: [[Double]],
        v0: Double,
        eps: Double,
        n: Int = 15,
        maxShift: Int = 6
    ) -> (r: Double, q: Double, logLikelihood: Double) {
        var windowR = (0.002, 0.08)
        var windowQ = (0.001, 0.15)
        var rr: [Double] = []
        var qq: [Double] = []
        var best = (i: 0, j: 0)
        for _ in 0...maxShift {
            rr = geomspace(windowR.0, windowR.1, n)
            qq = geomspace(windowQ.0, windowQ.1, n)
            let likelihoods = gridLogLikelihoods(series, v0: v0, eps: eps, rr: rr, qq: qq)
            let m = argmax(likelihoods)
            best = (m / n, m % n)
            var edge = false
            if best.i == 0 {
                windowR = (windowR.0 / 4, windowR.1 / 4); edge = true
            } else if best.i == n - 1 {
                windowR = (windowR.0 * 4, windowR.1 * 4); edge = true
            }
            if best.j == 0 {
                windowQ = (windowQ.0 / 4, windowQ.1 / 4); edge = true
            } else if best.j == n - 1 {
                windowQ = (windowQ.0 * 4, windowQ.1 * 4); edge = true
            }
            if !edge { break }
        }
        let rr2 = geomspace(rr[max(best.i - 1, 0)], rr[min(best.i + 1, n - 1)], n)
        let qq2 = geomspace(qq[max(best.j - 1, 0)], qq[min(best.j + 1, n - 1)], n)
        let likelihoods = gridLogLikelihoods(series, v0: v0, eps: eps, rr: rr2, qq: qq2)
        let m = argmax(likelihoods)
        return (rr2[m / n] * rr2[m / n], qq2[m % n] * qq2[m % n], likelihoods[m])
    }

    static func gridLogLikelihoods(_ series: [[Double]], v0: Double, eps: Double, rr: [Double], qq: [Double]) -> [Double] {
        var out: [Double] = []
        out.reserveCapacity(rr.count * qq.count)
        for r in rr {
            for q in qq {
                out.append(kalmanLogLikelihood(series, r: r * r, q: q * q, eps: eps, v0: v0))
            }
        }
        return out
    }

    /// Server `_kf_loglik_grid` for one (R, q): constant-velocity Kalman on each of the two
    /// series with a uniform outlier mixture and soft updates.
    static func kalmanLogLikelihood(_ series: [[Double]], r: Double, q: Double, eps: Double, v0: Double) -> Double {
        let n = series.first?.count ?? 0
        var x = [Double](repeating: .nan, count: n)
        var v = [Double](repeating: 0, count: n)
        var pxx = [Double](repeating: 0, count: n)
        var pxv = [Double](repeating: 0, count: n)
        var pvv = [Double](repeating: v0, count: n)
        let logKeep = log1p(-eps)
        let logOutlier = log(eps) + logUniform1D
        var total = 0.0
        for y in series {
            var stepTotal = 0.0
            for i in 0..<n {
                x[i] = x[i] + v[i]
                pxx[i] = pxx[i] + 2 * pxv[i] + pvv[i] + q / 4
                pxv[i] = pxv[i] + pvv[i] + q / 2
                pvv[i] = pvv[i] + q
                let isNew = x[i].isNaN && y[i].isFinite
                if isNew {
                    x[i] = y[i]; v[i] = 0; pxx[i] = r; pxv[i] = 0; pvv[i] = v0
                }
                let ok = y[i].isFinite && x[i].isFinite && !isNew
                let s = pxx[i] + r
                let innovation = ok ? y[i] - x[i] : 0
                let lg = -0.5 * (innovation * innovation / s + log(2 * Double.pi * s))
                let lmix = logAddExp(logKeep + lg, logOutlier)
                stepTotal += ok ? lmix : 0
                let weight = ok ? exp(logKeep + lg - lmix) : 0
                let kx = pxx[i] / s, kv = pxv[i] / s
                x[i] = x[i] + weight * kx * innovation
                v[i] = v[i] + weight * kv * innovation
                let (oldXX, oldXV, oldVV) = (pxx[i], pxv[i], pvv[i])
                pvv[i] = oldVV - weight * oldXV * oldXV / s
                pxv[i] = oldXV - weight * oldXX * oldXV / s
                pxx[i] = oldXX - weight * oldXX * oldXX / s
            }
            total += stepTotal
        }
        return total
    }

    // MARK: Decoder

    /// The Kalman state of one hypothesis over both legs: arrays of 16 (side, joint, axis).
    struct Bank {
        var x: [Double]
        var v: [Double]
        var pxx: [Double]
        var pxv: [Double]
        var pvv: [Double]

        init(observation: [Double], r: [Double], v0: [Double]) {
            x = observation
            v = [Double](repeating: 0, count: 16)
            pxx = (0..<16).map { r[$0 % 8] }
            pxv = [Double](repeating: 0, count: 16)
            pvv = (0..<16).map { v0[$0 % 8] }
        }

        func predicted(q: [Double]) -> Bank {
            var b = self
            for i in 0..<16 {
                b.x[i] = x[i] + v[i]
                b.pxx[i] = pxx[i] + 2 * pxv[i] + pvv[i] + q[i % 8] / 4
                b.pxv[i] = pxv[i] + pvv[i] + q[i % 8] / 2
                b.pvv[i] = pvv[i] + q[i % 8]
            }
            return b
        }

        /// Server `_Bank.loglik_update`: (log likelihood, updated bank) for one frame's observation.
        func updated(with y: [Double], r: [Double], eps: [Double], v0: [Double]) -> (Double, Bank) {
            var b = self
            var total = 0.0
            for side in 0..<2 {
                for joint in 0..<4 {
                    let i0 = (side * 4 + joint) * 2, i1 = i0 + 1
                    let isNew = (x[i0].isNaN || x[i1].isNaN) && y[i0].isFinite && y[i1].isFinite
                    if isNew {
                        for i in [i0, i1] {
                            b.x[i] = y[i]; b.v[i] = 0; b.pxx[i] = r[i % 8]; b.pxv[i] = 0; b.pvv[i] = v0[i % 8]
                        }
                    }
                    let s0 = b.pxx[i0] + r[i0 % 8], s1 = b.pxx[i1] + r[i1 % 8]
                    let inn0 = y[i0] - b.x[i0], inn1 = y[i1] - b.x[i1]
                    let lg = -0.5 * ((inn0 * inn0 / s0 + log(2 * Double.pi * s0))
                        + (inn1 * inn1 / s1 + log(2 * Double.pi * s1)))
                    let ok = lg.isFinite && !isNew
                    let observed = ok ? lg : 0
                    let logKeep = log1p(-eps[joint])
                    let lmix = logAddExp(logKeep + observed, log(eps[joint]) + logUniform2D)
                    let weight = ok ? exp(logKeep + observed - lmix) : 0
                    total += ok ? lmix : 0
                    for (i, innovation) in [(i0, ok ? inn0 : 0), (i1, ok ? inn1 : 0)] {
                        let s = i == i0 ? s0 : s1
                        let kx = b.pxx[i] / s, kv = b.pxv[i] / s
                        b.x[i] = b.x[i] + weight * kx * innovation
                        b.v[i] = b.v[i] + weight * kv * innovation
                        let (oldXX, oldXV, oldVV) = (b.pxx[i], b.pxv[i], b.pvv[i])
                        b.pvv[i] = oldVV - weight * oldXV * oldXV / s
                        b.pxv[i] = oldXV - weight * oldXX * oldXV / s
                        b.pxx[i] = oldXX - weight * oldXX * oldXX / s
                    }
                }
            }
            return (total, b)
        }

        /// Equal signatures have identical futures (Server merges on the arrays' bytes).
        var signature: [UInt64] {
            (x + v + pxx + pxv + pvv).map(\.bitPattern)
        }
    }

    /// Server `_log_surv`: log probability that a swap lasts at least k frames (beta-geometric).
    static func logSurvival(_ k: Int, _ a: Double, _ b: Double) -> Double {
        let k = Double(k)
        return lgamma(a + k - 1) + lgamma(a + b) - lgamma(a + k - 1 + b) - lgamma(a)
    }

    /// Server `hazard`: probability that a swap that has lasted k frames ends at the next.
    static func hazard(_ k: Int, prior: Prior) -> Double {
        let components = [(1 - prior.wU, prior.a, prior.b), (prior.wU, 1.0, 1.0)]
        let logWeights = components.map { log($0.0) + logSurvival(k, $0.1, $0.2) }
        let top = logWeights.max()!
        var weights = logWeights.map { exp($0 - top) }
        let sum = weights.reduce(0, +)
        weights = weights.map { $0 / sum }
        var h = 0.0
        for (weight, component) in zip(weights, components) {
            h += weight * component.2 / (component.1 + component.2 + Double(k) - 1)
        }
        return h
    }

    /// Server `_trans_row`: log probabilities of moving from `state` (held k frames) to 0...3.
    static func transitionRow(_ state: Int, _ k: Int, prior: Prior) -> [Double] {
        let total = prior.split.reduce(0, +)
        let split = prior.split.map { $0 / total }
        let splitSum = split.reduce(0, +)
        var row = [Double](repeating: 0, count: 4)
        if state == 0 {
            row[0] = 1 - prior.p01
            for s in 1...3 { row[s] = prior.p01 * split[s - 1] }
        } else {
            let h = hazard(k, prior: prior)
            let other = prior.p01 * (splitSum - split[state - 1])
            for s in 1...3 where s != state { row[s] = prior.p01 * split[s - 1] }
            row[0] = h * (1 - other)
            row[state] = (1 - h) * (1 - other)
        }
        return row.map { log($0) }
    }

    struct Hypothesis {
        var score: Double
        var path: [Int]
        var held: Int
        var bank: Bank
    }

    /// Stable sort by descending score, as Python's `sorted(key=lambda h: -h[0])`.
    static func byScore(_ hypotheses: [Hypothesis]) -> [Hypothesis] {
        hypotheses.enumerated()
            .sorted { $0.element.score != $1.element.score ? $0.element.score > $1.element.score : $0.offset < $1.offset }
            .map(\.element)
    }

    /// Server `_beam_decode`: multiple-hypothesis tracking; hypotheses whose state, hold and Kalman
    /// state are identical are merged (probabilities added). Returns the best path and per-frame
    /// marginals over the kept hypotheses.
    static func beamDecode(
        _ a: Features, r: [Double], q: [Double], eps: [Double], v0: [Double], prior: Prior, beam: Int
    ) -> (path: [Int], marginals: [[Double]]) {
        let observations = (0..<4).map { s in a.map { groupSwap($0, state: s) } }
        let splitTotal = prior.split.reduce(0, +)
        let split = prior.split.map { $0 / splitTotal }
        let initial = [1 - prior.pi, prior.pi * split[0], prior.pi * split[1], prior.pi * split[2]].map { log($0) }
        var hypotheses = byScore((0..<4).map {
            Hypothesis(score: initial[$0], path: [$0], held: 1, bank: Bank(observation: observations[$0][0], r: r, v0: v0))
        })
        var rows: [[Int]: [Double]] = [:]
        for t in 1..<max(1, a.count) {
            var candidates: [Hypothesis] = []
            candidates.reserveCapacity(hypotheses.count * 4)
            for hypothesis in hypotheses {
                let last = hypothesis.path[hypothesis.path.count - 1]
                let key = [last, hypothesis.held]
                let row = rows[key] ?? transitionRow(last, hypothesis.held, prior: prior)
                rows[key] = row
                let predicted = hypothesis.bank.predicted(q: q)
                for s in 0..<4 {
                    let (logLikelihood, bank) = predicted.updated(with: observations[s][t], r: r, eps: eps, v0: v0)
                    candidates.append(Hypothesis(
                        score: hypothesis.score + row[s] + logLikelihood,
                        path: hypothesis.path + [s],
                        held: s == last ? hypothesis.held + 1 : 1,
                        bank: bank
                    ))
                }
            }
            var groups: [Hypothesis] = []
            var groupOf: [[UInt64]: Int] = [:]
            for candidate in byScore(candidates) {
                let signature = [UInt64(candidate.path.last!), UInt64(candidate.held)] + candidate.bank.signature
                if let index = groupOf[signature] {
                    groups[index].score = logAddExp(groups[index].score, candidate.score)
                } else {
                    groupOf[signature] = groups.count
                    groups.append(candidate)
                }
            }
            let kept = Array(byScore(groups).prefix(beam))
            let top = kept[0].score
            hypotheses = kept.map { var h = $0; h.score -= top; return h }
        }
        var weights = hypotheses.map { exp($0.score) }
        let sum = weights.reduce(0, +)
        weights = weights.map { $0 / sum }
        let marginals = (0..<a.count).map { t in
            (0..<4).map { s in
                zip(weights, hypotheses).reduce(0.0) { $0 + ($1.1.path[t] == s ? $1.0 : 0) }
            }
        }
        return (hypotheses[0].path, marginals)
    }

    /// Server `decode`: decode with beam b and 2b until the path stops changing (b at most 256).
    static func decode(
        _ a: Features, r: [Double], q: [Double], eps: [Double], v0: [Double], prior: Prior,
        beam: Int = 32, maxBeam: Int = 256
    ) -> (path: [Int], marginals: [[Double]]) {
        var beam = beam
        var result = beamDecode(a, r: r, q: q, eps: eps, v0: v0, prior: prior, beam: beam)
        while beam < maxBeam {
            let next = beamDecode(a, r: r, q: q, eps: eps, v0: v0, prior: prior, beam: beam * 2)
            if next.path == result.path { return next }
            result = next
            beam *= 2
        }
        return result
    }

    // MARK: Limb-length check

    /// Server `limb_asymmetry`: |left - right| thigh plus |left - right| shank length, per frame.
    static func limbAsymmetry(_ keypoints: [[Point]]) -> [Double] {
        keypoints.map { joints in
            func length(_ a: Int, _ b: Int) -> Double {
                let dx = joints[a].x - joints[b].x, dy = joints[a].y - joints[b].y
                return (dx * dx + dy * dy).squareRoot()
            }
            return abs(length(11, 13) - length(12, 14)) + abs(length(13, 15) - length(14, 16))
        }
    }

    static func applyStates(_ keypoints: [[Point]], state: [Int]) -> [[Point]] {
        zip(keypoints, state).map { joints, s in
            var joints = joints
            for (a, b) in pairs[s] { joints.swapAt(a, b) }
            return joints
        }
    }

    /// Server `reject_asymmetric_swaps`: undo every knee-only run whose swapped legs are less
    /// symmetric than the model's own (median over the run's frames not cut by the edge).
    static func rejectAsymmetricSwaps(_ keypoints: [[Point]], state: [Int], unknown: [Bool]) -> (state: [Int], rejected: [Int]) {
        var state = state
        var rejected = [Int](repeating: 0, count: state.count)
        let before = limbAsymmetry(keypoints)
        let after = limbAsymmetry(applyStates(keypoints, state: state))
        var start = 0
        while start < state.count {
            var end = start + 1
            while end < state.count, state[end] == state[start] { end += 1 }
            if state[start] == 2 {
                let run = Array(start..<end)
                let unseen = run.filter { !unknown[$0] }
                let seen = unseen.isEmpty ? run : unseen
                let a0 = median(seen.map { before[$0] }.filter { !$0.isNaN })
                let a1 = median(seen.map { after[$0] }.filter { !$0.isNaN })
                if a0.isFinite, a1.isFinite, a1 > a0 {
                    for t in run { state[t] = 0; rejected[t] = 2 }
                }
            }
            start = end
        }
        return (state, rejected)
    }

    // MARK: numpy helpers

    /// np.median (NaN for an empty input).
    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return .nan }
        if values.contains(where: \.isNaN) { return .nan }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// np.argmax: the first maximum.
    static func argmax(_ values: [Double]) -> Int {
        var best = 0
        for index in values.indices where values[index] > values[best] || (values[index].isNaN && !values[best].isNaN) {
            best = index
            if values[index].isNaN { break }
        }
        return best
    }

    /// np.minimum.reduce: NaN when any value is NaN.
    static func nanMinimum(_ values: [Double]) -> Double {
        if values.contains(where: \.isNaN) { return .nan }
        return values.min() ?? .nan
    }

    /// np.logaddexp.
    static func logAddExp(_ x: Double, _ y: Double) -> Double {
        if x == y { return x + M_LN2 }
        let difference = x - y
        if difference > 0 { return x + log1p(exp(-difference)) }
        if difference <= 0 { return y + log1p(exp(difference)) }
        return difference
    }

    /// np.geomspace(start, stop, n): 10 ** linspace(log10(start), log10(stop), n), ends exact.
    static func geomspace(_ start: Double, _ stop: Double, _ n: Int) -> [Double] {
        let logStart = log10(start), logStop = log10(stop)
        let step = (logStop - logStart) / Double(n - 1)
        var out = (0..<n).map { pow(10.0, Double($0) * step + logStart) }
        out[0] = start
        out[n - 1] = stop
        return out
    }
}
