import Foundation

/// Server's 2D cleanup of the runner's H36M17 points before MotionAGFormer lifts them:
/// `MotionAGFormer/demo/vis.py::_smooth_and_constrain_2d` as it runs for Mix B
/// (`leg_identity_dp_enabled = false`, so no pre-DP leg swap and no leg smoothing).
///
/// Without it Local lifted raw points: the 2D model often labels a side-on runner's
/// arms the wrong way round (Server swapped the arms back on 36 of 78 frames of one
/// clip), and the 3D arms ended 0.2 (normalised) away from Server's. Running Server's
/// cleanup on that clip's iPad points brought the 3D gap from 0.103 to 0.053.
///
/// Points are in the runner crop's pixels, one array of 17 points per frame of one
/// camera, in time order. Fixtures in Tests/RunnerAnalysisKitTests/Fixtures/keypoint_cleanup
/// hold Server's output for real iPad runs (scripts/parity/dump_keypoint_cleanup_fixture.py).
enum Keypoint2DCleanup {
    typealias Point = SIMD2<Double>

    /// Cleaned points, same shape as `points`. `scores` holds each point's confidence and
    /// `boxHeights` the runner box height per frame (it scales the jump thresholds).
    static func clean(points: [[Point]], scores: [[Double]], boxHeights: [Double]?) -> [[Point]] {
        let frameCount = points.count
        guard frameCount > 0, points.allSatisfy({ $0.count == jointCount }),
              scores.count == frameCount, scores.allSatisfy({ $0.count == jointCount })
        else { return points }

        var keypoints = prefillLowConfidence(points, scores: scores)
        keypoints = correctArmSwaps(keypoints)
        let crossingBeforePrefill = ankleCrossing(keypoints)
        keypoints = prefillAnkleCrossing(keypoints)

        let scale = boxScale(boxHeights, frameCount: frameCount)
        let lowConfidence = lowConfidenceFillMask(keypoints, scores: scores)
        var bilateral = Array(repeating: Array(repeating: false, count: jointCount), count: frameCount)
        for joint in 0..<jointCount where !legJoints.contains(joint) {
            for frame in 1..<max(1, frameCount - 1) {
                let threshold = Double(jointMaxPixels[joint]) * scale[frame]
                let previous = keypoints[frame - 1][joint]
                let current = keypoints[frame][joint]
                let next = keypoints[frame + 1][joint]
                let toPrevious = distance(current, previous)
                let toNext = distance(current, next)
                let span = distance(next, previous)
                bilateral[frame][joint] = toPrevious > threshold && toNext > threshold
                    && span < toPrevious && span < toNext
            }
        }

        var bad = Array(repeating: Array(repeating: false, count: jointCount), count: frameCount)
        let crossing = zip(crossingBeforePrefill, ankleCrossing(keypoints)).map { $0 || $1 }
        for frame in 0..<frameCount {
            let pointBad = (0..<jointCount).filter { lowConfidence[frame][$0] || bilateral[frame][$0] }
            let frameBad = pointBad.count >= frameBadJointCount
            for joint in 0..<jointCount {
                bad[frame][joint] = lowConfidence[frame][joint] || bilateral[frame][joint] || frameBad
            }
            // Leg labels may still be wrong here: only hard failures replace leg points,
            // plus crossing ankles, which are geometrically invalid.
            for knee in [2, 5] {
                bad[frame][knee] = bad[frame][knee] && (lowConfidence[frame][knee] || frameBad)
            }
            for ankle in [3, 6] {
                bad[frame][ankle] = bad[frame][ankle]
                    && (lowConfidence[frame][ankle] || frameBad || crossing[frame])
            }
        }
        fillLeftArmByMirror(&keypoints, bad: &bad)

        let frames = Array(0..<frameCount)
        for joint in 0..<jointCount {
            let good = frames.filter { !bad[$0][joint] }
            guard !good.isEmpty else { continue }
            var filled: [Point]
            if let parent = legParent[joint] {
                // Bridge the parent->joint vector, so a limb keeps swinging through a gap.
                let relative = frames.map { keypoints[$0][joint] - keypoints[$0][parent] }
                let bridged = interpolate(relative, good: good)
                filled = frames.map { bridged[$0] + keypoints[$0][parent] }
            } else {
                filled = interpolate(frames.map { keypoints[$0][joint] }, good: good)
            }
            var window = min(sgWindowByJoint[joint], frameCount)
            if window.isMultiple(of: 2) { window -= 1 }
            if !legJoints.contains(joint), window >= sgPolynomialOrder + 2, frameCount >= window {
                let xs = SavitzkyGolay.smooth(filled.map(\.x), window: window, polynomialOrder: sgPolynomialOrder)
                let ys = SavitzkyGolay.smooth(filled.map(\.y), window: window, polynomialOrder: sgPolynomialOrder)
                filled = zip(xs, ys).map { Point($0, $1) }
            }
            for frame in frames { keypoints[frame][joint] = filled[frame] }
        }

        normalizeBoneLengths(&keypoints)
        applyElbowLimits(&keypoints)
        return keypoints
    }

    // MARK: - Server constants (vis.py)

    static let jointCount = 17
    static let confidenceThreshold = 0.50
    static let hardConfidenceThreshold = 0.20
    static let deviationFactor = 2.0
    static let frameBadJointCount = 11
    static let sgPolynomialOrder = 2
    static let swapLookback = 7
    static let swapThreshold = 0.75
    static let ankleCrossingPixels = 12.0

    /// `_JOINT_MAX_PX`: per-joint frame-to-frame jump allowance (px), float32 as on Server.
    static let jointMaxPixels: [Float] = [
        10.35, 11.76, 19.62, 63.90,
        15.35, 25.38, 63.49,
        12.49, 14.23, 12.10, 12.92,
        17.77, 36.43, 50.29,
        15.14, 35.21, 50.69,
    ]
    /// `_VIDEO_VECTOR_THRESHOLD_FLOOR`.
    static let vectorThresholdFloor: [Double] = [
        6, 6, 8, 12,
        6, 8, 12,
        6, 6, 6, 6,
        6, 8, 10,
        6, 8, 10,
    ]
    /// `_SG_WINDOW_BY_JOINT`.
    static let sgWindowByJoint = [15, 11, 7, 3, 11, 7, 3, 15, 15, 15, 15, 13, 15, 13, 13, 15, 13]
    /// `_LEG_PARENT` and `_LEG_JOINTS`.
    static let legParent = [2: 1, 3: 2, 5: 4, 6: 5]
    static let legJoints: Set<Int> = [1, 2, 3, 4, 5, 6]
    /// `_NON_LEG_BONES`, root to leaf.
    static let nonLegBones = [
        (0, 7), (7, 8), (8, 9), (9, 10), (8, 11), (11, 12), (12, 13), (8, 14), (14, 15), (15, 16),
    ]
    /// `_NON_LEG_LIMITS`: (proximal, joint, distal, minimum degrees).
    static let elbowLimits = [(11, 12, 13, 15.0), (14, 15, 16, 15.0)]

    // MARK: - Steps

    /// `_soft_low_conf_fill_mask`: hard low-confidence points, and moderately low ones whose
    /// position strays from the line through the joint's confident frames.
    static func lowConfidenceFillMask(_ keypoints: [[Point]], scores: [[Double]]) -> [[Bool]] {
        let frameCount = keypoints.count
        var fill = scores.map { $0.map { $0 < hardConfidenceThreshold } }
        for joint in 0..<jointCount where !legJoints.contains(joint) {
            let suspect = (0..<frameCount).filter {
                scores[$0][joint] < confidenceThreshold && scores[$0][joint] >= hardConfidenceThreshold
            }
            guard !suspect.isEmpty else { continue }
            let good = (0..<frameCount).filter { scores[$0][joint] >= confidenceThreshold }
            guard good.count >= 2 else {
                for frame in suspect { fill[frame][joint] = true }
                continue
            }
            let series = keypoints.map { $0[joint] }
            let line = interpolate(series, good: good)
            let limit = Double(jointMaxPixels[joint]) * deviationFactor
            for frame in suspect {
                fill[frame][joint] = distance(series[frame], line[frame]) > limit
            }
        }
        return fill
    }

    /// `_prefill_low_confidence`: bridge each joint's bad low-confidence frames before the
    /// swap checks compare vectors.
    static func prefillLowConfidence(_ keypoints: [[Point]], scores: [[Double]]) -> [[Point]] {
        let fill = lowConfidenceFillMask(keypoints, scores: scores)
        var filled = keypoints
        for joint in 0..<jointCount {
            let good = keypoints.indices.filter { !fill[$0][joint] }
            guard !good.isEmpty, good.count < keypoints.count else { continue }
            let bridged = interpolate(keypoints.map { $0[joint] }, good: good)
            for frame in keypoints.indices { filled[frame][joint] = bridged[frame] }
        }
        return filled
    }

    /// `_correct_arm_swaps`: swap a frame's arm labels when the swapped arms match the last
    /// `swapLookback` corrected frames clearly better (cost below 75%).
    static func correctArmSwaps(_ keypoints: [[Point]]) -> [[Point]] {
        let (leftShoulder, leftElbow, leftWrist) = (11, 12, 13)
        let (rightShoulder, rightElbow, rightWrist) = (14, 15, 16)
        var result = keypoints
        guard keypoints.count > swapLookback else { return result }
        for frame in swapLookback..<keypoints.count {
            let history = result[(frame - swapLookback)..<frame]
            func reference(_ joint: Int, from shoulder: Int) -> Point {
                median(history.map { $0[joint] - $0[shoulder] })
            }
            let leftElbowReference = reference(leftElbow, from: leftShoulder)
            let leftWristReference = reference(leftWrist, from: leftShoulder)
            let rightElbowReference = reference(rightElbow, from: rightShoulder)
            let rightWristReference = reference(rightWrist, from: rightShoulder)
            let current = keypoints[frame]
            let leftElbowVector = current[leftElbow] - current[leftShoulder]
            let leftWristVector = current[leftWrist] - current[leftShoulder]
            let rightElbowVector = current[rightElbow] - current[rightShoulder]
            let rightWristVector = current[rightWrist] - current[rightShoulder]
            let keepCost = length(leftElbowVector - leftElbowReference)
                + length(leftWristVector - leftWristReference)
                + length(rightElbowVector - rightElbowReference)
                + length(rightWristVector - rightWristReference)
            let swapCost = length(rightElbowVector - leftElbowReference)
                + length(rightWristVector - leftWristReference)
                + length(leftElbowVector - rightElbowReference)
                + length(leftWristVector - rightWristReference)
            if swapCost < keepCost * swapThreshold {
                for (left, right) in [(leftShoulder, rightShoulder), (leftElbow, rightElbow), (leftWrist, rightWrist)] {
                    result[frame][left] = current[right]
                    result[frame][right] = current[left]
                }
            }
        }
        return result
    }

    /// `_detect_ankle_crossing`: frames whose two ankles are within 12 px.
    static func ankleCrossing(_ keypoints: [[Point]]) -> [Bool] {
        keypoints.map { distance($0[6], $0[3]) < ankleCrossingPixels }
    }

    /// `_prefill_ankle_crossing`: bridge both ankles' knee->ankle vectors across crossings.
    static func prefillAnkleCrossing(_ keypoints: [[Point]]) -> [[Point]] {
        let crossing = ankleCrossing(keypoints)
        let good = keypoints.indices.filter { !crossing[$0] }
        guard !good.isEmpty, good.count < keypoints.count else { return keypoints }
        var filled = keypoints
        for (ankle, knee) in [(6, 5), (3, 2)] {
            let bridged = interpolate(keypoints.map { $0[ankle] - $0[knee] }, good: good)
            for frame in keypoints.indices { filled[frame][ankle] = bridged[frame] + keypoints[frame][knee] }
        }
        return filled
    }

    /// `_fill_left_arm_by_mirror`: a bad left elbow or wrist takes the right arm's vector
    /// mirrored horizontally (arms swing in anti-phase), when shoulders and the right
    /// counterpart are good.
    static func fillLeftArmByMirror(_ keypoints: inout [[Point]], bad: inout [[Bool]]) {
        let (leftShoulder, rightShoulder) = (11, 14)
        for (left, right) in [(12, 15), (13, 16)] {
            for frame in keypoints.indices where bad[frame][left] {
                guard !bad[frame][right], !bad[frame][leftShoulder], !bad[frame][rightShoulder] else { continue }
                let rightVector = keypoints[frame][right] - keypoints[frame][rightShoulder]
                let shoulder = keypoints[frame][leftShoulder]
                keypoints[frame][left] = Point(shoulder.x - rightVector.x, shoulder.y + rightVector.y)
                bad[frame][left] = false
            }
        }
    }

    /// `_normalize_bone_lengths_2d`: pull a bone 80% towards its median length in frames where
    /// it is more than 10% off.
    static func normalizeBoneLengths(_ keypoints: inout [[Point]]) {
        for (parent, child) in nonLegBones {
            let lengths = keypoints.map { length($0[child] - $0[parent]) }
            let valid = lengths.filter { $0 > 1 }
            guard valid.count >= 2 else { continue }
            let reference = median(valid)
            for frame in keypoints.indices {
                let ratio = lengths[frame] > 1 ? reference / lengths[frame] : 1
                guard abs(ratio - 1) > 0.10 else { continue }
                let normalized = keypoints[frame][parent] + (keypoints[frame][child] - keypoints[frame][parent]) * ratio
                keypoints[frame][child] = keypoints[frame][child] * 0.2 + normalized * 0.8
            }
        }
    }

    /// `_apply_anatomical_limits_2d` for the elbows: rotate the wrist about the elbow until the
    /// elbow angle is at least 15 degrees.
    static func applyElbowLimits(_ keypoints: inout [[Point]]) {
        for (proximal, joint, distal, minimumDegrees) in elbowLimits {
            for frame in keypoints.indices {
                let centre = keypoints[frame][joint]
                let upper = keypoints[frame][proximal] - centre
                let lower = keypoints[frame][distal] - centre
                let upperLength = length(upper)
                let lowerLength = length(lower)
                guard upperLength > 1, lowerLength > 1 else { continue }
                let cosine = (upper.x * lower.x + upper.y * lower.y) / max(upperLength * lowerLength, 1e-8)
                let degrees = acos(min(1, max(-1, cosine))) * 180 / .pi
                guard degrees < minimumDegrees else { continue }
                var delta = (minimumDegrees - degrees) * .pi / 180
                if upper.x * lower.y - upper.y * lower.x < 0 { delta = -delta }
                let rotated = Point(
                    lower.x * cos(delta) - lower.y * sin(delta),
                    lower.x * sin(delta) + lower.y * cos(delta)
                )
                keypoints[frame][distal] = centre + rotated
            }
        }
    }

    /// `_load_bbox_heights` scale: box height over the median height, clipped to 0.6...1.8;
    /// 1 everywhere without heights. Frames without a height take the nearest earlier one.
    static func boxScale(_ heights: [Double]?, frameCount: Int) -> [Double] {
        guard let heights, heights.count == frameCount else { return Array(repeating: 1, count: frameCount) }
        let valid = heights.filter { $0 > 0 }
        guard !valid.isEmpty else { return Array(repeating: 1, count: frameCount) }
        let reference = median(valid)
        var filled = heights
        var last = 0.0
        for index in filled.indices {
            if filled[index] > 0 { last = filled[index] } else if last > 0 { filled[index] = last }
        }
        last = 0
        for index in filled.indices.reversed() {
            if filled[index] > 0 { last = filled[index] } else if last > 0 { filled[index] = last }
        }
        return filled.map { min(1.8, max(0.6, max($0, 1) / reference)) }
    }

    // MARK: - Numerics

    /// `np.interp` of every frame through the `good` frames (held flat beyond the ends).
    static func interpolate(_ values: [Point], good: [Int]) -> [Point] {
        guard let first = good.first, let last = good.last else { return values }
        var result = values
        var segment = 0
        for frame in values.indices {
            if frame <= first {
                result[frame] = values[first]
            } else if frame >= last {
                result[frame] = values[last]
            } else {
                while good[segment + 1] < frame { segment += 1 }
                let lower = good[segment]
                let upper = good[segment + 1]
                let fraction = Double(frame - lower) / Double(upper - lower)
                result[frame] = values[lower] + (values[upper] - values[lower]) * fraction
            }
        }
        return result
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    /// Component-wise median, as `np.median(..., axis=0)`.
    static func median(_ points: [Point]) -> Point {
        Point(median(points.map(\.x)), median(points.map(\.y)))
    }

    static func length(_ vector: Point) -> Double {
        (vector.x * vector.x + vector.y * vector.y).squareRoot()
    }

    static func distance(_ lhs: Point, _ rhs: Point) -> Double {
        length(lhs - rhs)
    }
}

/// Savitzky-Golay smoothing with scipy's `mode='mirror'` edges, as Server's
/// `savgol_filter(..., mode='mirror')`.
enum SavitzkyGolay {
    static func smooth(_ values: [Double], window: Int, polynomialOrder: Int) -> [Double] {
        precondition(window > polynomialOrder && !window.isMultiple(of: 2))
        guard values.count >= window else { return values }
        let half = window / 2
        let columns = polynomialOrder + 1
        var normal = Array(repeating: Array(repeating: 0.0, count: columns), count: columns)
        for x in -half...half {
            let powers = (0..<columns).map { pow(Double(x), Double($0)) }
            for row in 0..<columns {
                for column in 0..<columns {
                    normal[row][column] += powers[row] * powers[column]
                }
            }
        }
        guard let inverse = invert(normal) else { return values }
        let coefficients = (-half...half).map { x in
            (0..<columns).reduce(0.0) {
                $0 + inverse[0][$1] * pow(Double(x), Double($1))
            }
        }
        return values.indices.map { index in
            coefficients.enumerated().reduce(0.0) { sum, item in
                let candidate = index + item.offset - half
                let mirrored: Int
                if candidate < 0 {
                    mirrored = -candidate
                } else if candidate >= values.count {
                    mirrored = 2 * values.count - candidate - 2
                } else {
                    mirrored = candidate
                }
                return sum + item.element * values[mirrored]
            }
        }
    }

    private static func invert(_ matrix: [[Double]]) -> [[Double]]? {
        let count = matrix.count
        var augmented = matrix.enumerated().map { row, values in
            values + (0..<count).map { row == $0 ? 1.0 : 0.0 }
        }
        for column in 0..<count {
            guard let pivotRow = (column..<count).max(by: {
                abs(augmented[$0][column]) < abs(augmented[$1][column])
            }), abs(augmented[pivotRow][column]) > 1e-12 else { return nil }
            augmented.swapAt(column, pivotRow)
            let pivot = augmented[column][column]
            for item in 0..<(2 * count) { augmented[column][item] /= pivot }
            for row in 0..<count where row != column {
                let factor = augmented[row][column]
                for item in 0..<(2 * count) {
                    augmented[row][item] -= factor * augmented[column][item]
                }
            }
        }
        return augmented.map { Array($0[count..<(2 * count)]) }
    }
}
