import Foundation

/// Server's step analysis for a running trial, from its tracked ankle rows to measured steps:
/// runner-analysis-pipeline core/steps as the pipeline runs it (core/pipeline/speed_and_legs.py),
/// without the long-jump stage.
///
/// 1. Touchdowns (touchdown.py `detect_steps`, per camera): peaks of the low-passed lower-ankle
///    height, raw peaks rescued in large gaps, short duplicates dropped, feet labelled by
///    alternation checked against which ankle is lower; labels carried across cameras.
/// 2. Contacts (refresh.py `correct_steps`): each step's heel, then big toe, then ankle, checked
///    against the runway, the camera's ground band and the ankle (contact_validation.py); the
///    other foot's point when the chosen one is off the calibrated strip; a step without a valid
///    point is rejected. A contact clearly higher than its neighbours' takes a neighbouring
///    frame's point (contact_reselect.py).
/// 3. Positions (homography_events.py): homography world points, cross-track jumps replaced by
///    interpolation, implausible speeds flagged, step lengths with world X clamped to the
///    calibrated span.
///
/// Pinned to Server on its own sessions by ServerStepAnalysisTests
/// (scripts/parity/dump_step_analysis_fixture.py).
enum ServerStepAnalysis {
    enum Side: String, Sendable {
        case left, right

        var other: Side { self == .left ? .right : .left }
    }

    enum FootJoint: String, Sendable, CaseIterable {
        case heel
        case bigToe = "big_toe"
    }

    struct Point: Equatable, Sendable {
        var x: Double
        var y: Double
        var conf: Double
    }

    /// One frame of the tracked stream (records.py `load_ankle_positions`).
    struct AnkleRow: Equatable, Sendable {
        var seqFrame: Int
        var origFrame: Int
        var timeS: Double
        var seqTimeS: Double
        var cam: Int
        var left: Point
        var right: Point

        var lowerFoot: Side { right.y >= left.y ? .right : .left }
        var lower: Point { lowerFoot == .right ? right : left }
        func ankle(_ side: Side) -> Point { side == .left ? left : right }
    }

    /// Heel and big toe of each foot for one stream frame (records.py `load_foot_contact_positions`).
    typealias FootContacts = [Side: [FootJoint: Point]]

    /// One camera as Server's config gives it, already turned to the running direction.
    struct Camera: Equatable, Sendable {
        var homographySource: [AnalysisPoint]?
        var homographyWorld: [AnalysisPoint]?
        var startLine: [AnalysisPoint]?
        var endLine: [AnalysisPoint]?
        var distanceM: Double?
    }

    struct Event: Equatable, Sendable {
        var seqFrame: Int
        var origFrame: Int
        var timeS: Double
        var seqTimeS: Double
        var cam: Int
        var foot: Side
        var ankle: Point
        var contactJoint = ""
        var contactX = Double.nan
        var contactY = Double.nan
        var contactConf = Double.nan
        var contactSelectionReason = ""
        var heelValid = false
        var bigToeValid = false
        var runwayValid = false
        var attachmentValid = false
        var groundBandValid = false
        var contactRejectionReason = ""
        var contactValid = false
        var trackPositionPx: Double?
        var worldX: Double?
        var worldY: Double?
        var stepLengthPx: Double?
        var stepLengthM: Double?
        var homographyLateralValid: Bool?
        var homographyYInterpolated: Bool?
        var rawWorldX: Double?
        var rawWorldY: Double?
    }

    struct Result: Equatable, Sendable {
        /// Measured steps in stream order.
        var events: [Event]
        /// Touchdowns without any valid contact point.
        var rejected: [Event]
        var averageStepLengthM: Double?
        var averageCadenceSPM: Double?
    }

    /// Server's step analysis of one running trial. `fps[i]` is camera i's frame rate; rows are
    /// the tracked stream in order, `seqFrame` their index.
    static func analyze(
        rows: [AnkleRow],
        footContacts: [Int: FootContacts],
        cameras: [Camera],
        distanceM: Double?,
        fps: [Double]
    ) -> Result {
        let calibrations = sequentialCalibrations(cameras, distanceM: distanceM)
        var detected: [Event] = []
        let cameraIndexes = Set(rows.map(\.cam)).sorted()
        for camera in cameraIndexes where camera < cameras.count {
            let cameraRows = rows.filter { $0.cam == camera }
            let next = rows.filter { $0.cam == camera + 1 }.sorted { $0.seqFrame < $1.seqFrame }
            let previous = rows.filter { $0.cam == camera - 1 }.sorted { $0.seqFrame < $1.seqFrame }
            detected += detectSteps(
                cameraRows,
                calibration: calibrations[camera],
                fps: fpsFor(fps, camera),
                lookahead: Array(next.prefix(lookaheadFrames)),
                lookbehind: Array(previous.suffix(lookaheadFrames))
            )
        }
        detected = stableSorted(detected) { $0.seqFrame < $1.seqFrame }
        detected = inheritFootLabelsAcrossCameras(detected)

        let rowsBySeq = Dictionary(rows.map { ($0.seqFrame, $0) }, uniquingKeysWith: { _, last in last })
        let contexts = contactValidationContexts(cameras, events: detected, rowsBySeq: rowsBySeq, footContacts: footContacts)
        var events: [Event] = []
        var rejected: [Event] = []
        var previousPositions: [Int: Double] = [:]
        for event in stableSorted(detected, by: { $0.seqFrame < $1.seqFrame }) {
            let (updated, isRejected) = rederive(
                event, rowsBySeq: rowsBySeq, calibrations: calibrations,
                footContacts: footContacts, contexts: contexts, previousPositions: &previousPositions
            )
            if isRejected { rejected.append(updated) } else { events.append(updated) }
        }
        reselectHighContacts(&events, rowsBySeq: rowsBySeq, footContacts: footContacts, contexts: contexts)
        events = stableSorted(events) { $0.seqFrame < $1.seqFrame }
        recomputeContactEventMetrics(&events, calibrations: calibrations, contexts: contexts)
        let lengths = events.compactMap(\.stepLengthM)
        return Result(
            events: events,
            rejected: rejected,
            averageStepLengthM: lengths.isEmpty ? nil : lengths.reduce(0, +) / Double(lengths.count),
            averageCadenceSPM: globalCadence(events, rows: rows)
        )
    }

    static let lookaheadFrames = 20
    static let defaultFPS = 30.0

    static func fpsFor(_ fps: [Double], _ camera: Int) -> Double {
        camera < fps.count && fps[camera] > 0 ? fps[camera] : defaultFPS
    }
}

// MARK: - Calibration (calibration.py)

extension ServerStepAnalysis {
    enum Mode: Equatable { case line, scale, pixel, homography }

    struct Calibration: Equatable {
        var mode: Mode
        var origin = (x: 0.0, y: 0.0)
        var direction = (x: 1.0, y: 0.0)
        var metersPerPixel: Double?
        var homography: ServerHomography?
        var worldXMin: Double?
        var worldXMax: Double?
        var cameraOffsetM = 0.0

        static func == (lhs: Calibration, rhs: Calibration) -> Bool {
            lhs.mode == rhs.mode && lhs.metersPerPixel == rhs.metersPerPixel && lhs.homography == rhs.homography
                && lhs.cameraOffsetM == rhs.cameraOffsetM
        }

        /// `_project`: world X for a homography camera, else pixels along the start -> end line.
        func project(_ x: Double, _ y: Double) -> Double {
            if mode == .homography, let homography { return homography.transform(x, y).x }
            return (x - origin.x) * direction.x + (y - origin.y) * direction.y
        }

        func world(_ x: Double, _ y: Double) -> (x: Double, y: Double)? {
            guard mode == .homography, let homography else { return nil }
            return homography.transform(x, y)
        }
    }

    static func midpoint(_ line: [AnalysisPoint]) -> (x: Double, y: Double) {
        ((line[0].x + line[1].x) / 2, (line[0].y + line[1].y) / 2)
    }

    /// `_make_calibration`: the start/end lines with a distance first, then the homography.
    static func makeCalibration(_ camera: Camera, distanceM: Double?) -> Calibration {
        let distance = (camera.distanceM ?? 0) != 0 ? camera.distanceM : distanceM
        if let start = camera.startLine, let end = camera.endLine, start.count == 2, end.count == 2,
           let distance, distance != 0 {
            let startMid = midpoint(start), endMid = midpoint(end)
            let dx = endMid.x - startMid.x, dy = endMid.y - startMid.y
            let span = (dx * dx + dy * dy).squareRoot()
            if span > 0 {
                return Calibration(mode: .line, origin: startMid, direction: (dx / span, dy / span), metersPerPixel: distance / span)
            }
        }
        if let source = camera.homographySource, let world = camera.homographyWorld, !source.isEmpty,
           let homography = ServerHomography(source: source, world: world) {
            let xs = world.map { Double(Float($0.x)) }
            return Calibration(mode: .homography, homography: homography, worldXMin: xs.min(), worldXMax: xs.max())
        }
        return Calibration(mode: .pixel)
    }

    /// `_build_sequential_calibrations`: each camera carries the runway span before it.
    static func sequentialCalibrations(_ cameras: [Camera], distanceM: Double?) -> [Calibration] {
        var offset = 0.0
        return cameras.map { camera in
            var calibration = makeCalibration(camera, distanceM: distanceM)
            calibration.cameraOffsetM = offset
            let span: Double
            if calibration.mode == .homography {
                span = (calibration.worldXMax ?? 0) - (calibration.worldXMin ?? 0)
            } else {
                let distance = (camera.distanceM ?? 0) != 0 ? camera.distanceM : distanceM
                span = distance ?? 0
            }
            offset += max(0, span)
            return calibration
        }
    }

    /// `_runway_geometry`: the clicked lane as a unit square; none for a homography camera.
    static func runwayGeometry(_ camera: Camera) -> ServerHomography? {
        if let source = camera.homographySource, !source.isEmpty { return nil }
        guard let start = camera.startLine, let end = camera.endLine, start.count == 2, end.count == 2 else { return nil }
        let polygon = [start[0], end[0], end[1], start[1]].map { ($0.x, $0.y) }
        return ServerHomography.fourPoint(source: polygon, destination: [(0, 0), (1, 0), (1, 1), (0, 1)])
    }

    static func withinRunwayQuad(_ local: (x: Double, y: Double)) -> Bool {
        -0.08 <= local.x && local.x <= 1.08 && -0.65 <= local.y && local.y <= 1.65
    }
}

// MARK: - Touchdowns (touchdown.py)

extension ServerStepAnalysis {
    struct Candidate {
        var rowIndex: Int
        var row: AnkleRow
        var foot: Side
        var ankle: Point
        var prominence: Double
        var source: String

        /// `_candidate_score`, compared as Python compares tuples.
        static func isBetter(_ lhs: Candidate, than rhs: Candidate) -> Bool {
            pythonTupleGreater([lhs.prominence, lhs.ankle.conf, lhs.ankle.y], [rhs.prominence, rhs.ankle.conf, rhs.ankle.y])
        }
    }

    struct PeakContext {
        var calibration: Calibration
        var fps: Double
        var peakDistance: Int
        var minStepFrames: Int
        var minTouchdownGapFrames: Int
        var rawProminence: Double
    }

    static func validTouchdownConf(_ conf: Double, _ minimum: Double) -> Bool {
        conf.isNaN || conf >= minimum
    }

    static func candidateWithinCalibratedRange(_ ankle: Point, _ calibration: Calibration) -> Bool {
        guard calibration.mode == .homography else { return true }
        let worldX = calibration.project(ankle.x, ankle.y)
        guard let low = calibration.worldXMin, let high = calibration.worldXMax else { return true }
        return low - 1.2 <= worldX && worldX <= high + 1.2
    }

    static func candidate(_ rows: [AnkleRow], _ calibration: Calibration, _ index: Int, _ prominence: Double, _ source: String) -> Candidate? {
        let row = rows[index]
        guard validTouchdownConf(row.lower.conf, 0.30) else { return nil }
        let candidate = Candidate(rowIndex: index, row: row, foot: row.lowerFoot, ankle: row.lower, prominence: prominence, source: source)
        return candidateWithinCalibratedRange(candidate.ankle, calibration) ? candidate : nil
    }

    static func trackPosition(_ candidate: Candidate, _ calibration: Calibration) -> Double {
        calibration.project(candidate.ankle.x, candidate.ankle.y)
    }

    /// `detect_steps` for one camera.
    static func detectSteps(
        _ rows: [AnkleRow],
        calibration: Calibration,
        fps: Double,
        lookahead: [AnkleRow],
        lookbehind: [AnkleRow]
    ) -> [Event] {
        guard !rows.isEmpty else { return [] }
        let minStepFrames = max(4, Int(fps / 4.5))
        let y = rows.map(\.lower.y)
        let rawIQR = nanPercentile(y, 75) - nanPercentile(y, 25)
        let context = PeakContext(
            calibration: calibration,
            fps: fps,
            peakDistance: max(3, Int(fps / 8.0)),
            minStepFrames: minStepFrames,
            minTouchdownGapFrames: max(3, minStepFrames / 2),
            rawProminence: max(rawIQR * 0.20, 1.5)
        )
        var candidates = smoothedCandidates(rows, y: y, lookbehind: lookbehind.map(\.lower.y), lookahead: lookahead.map(\.lower.y), context: context)
        candidates = suppressCloseTouchdowns(candidates, minimumGap: context.minTouchdownGapFrames)
        candidates = rescueRawPeaks(candidates, rows: rows, y: y, context: context)
        candidates = dedupeShortContacts(candidates, context: context)
        candidates = alternatingFootLabels(candidates, rows: rows, peakDistance: context.peakDistance)
        return candidates.map {
            Event(seqFrame: $0.row.seqFrame, origFrame: $0.row.origFrame, timeS: $0.row.timeS, seqTimeS: $0.row.seqTimeS,
                  cam: $0.row.cam, foot: $0.foot, ankle: $0.ankle)
        }
    }

    static func smoothedCandidates(_ rows: [AnkleRow], y: [Double], lookbehind: [Double], lookahead: [Double], context: PeakContext) -> [Candidate] {
        let offset = lookbehind.count
        let smooth = ButterworthLowPass.touchdownSignal(lookbehind + y + lookahead, fps: context.fps)
        let own = Array(smooth[offset..<(offset + y.count)])
        let prominence = max((nanPercentile(own, 75) - nanPercentile(own, 25)) * 0.20, 1.5)
        let peaks = PeakFinder.findPeaks(smooth, distance: context.peakDistance, prominence: prominence)
        return peaks.compactMap { peak in
            guard peak.index >= offset, peak.index < offset + y.count else { return nil }
            return candidate(rows, context.calibration, peak.index - offset, peak.prominence, "smooth")
        }
    }

    static func suppressCloseTouchdowns(_ candidates: [Candidate], minimumGap: Int) -> [Candidate] {
        var filtered: [Candidate] = []
        for candidate in candidates {
            guard let previous = filtered.last else { filtered.append(candidate); continue }
            if candidate.row.seqFrame - previous.row.seqFrame < minimumGap {
                if Candidate.isBetter(candidate, than: previous) { filtered[filtered.count - 1] = candidate }
            } else {
                filtered.append(candidate)
            }
        }
        return filtered
    }

    static func largeStepRescueThreshold(_ candidates: [Candidate], _ calibration: Calibration) -> Double? {
        guard candidates.count >= 3 else { return nil }
        let positions = candidates.map { trackPosition($0, calibration) }
        let lengths = (1..<positions.count).map { abs(positions[$0] - positions[$0 - 1]) }
        let typical = lengths.isEmpty ? 0 : nanMedian(lengths)
        var thresholds: [Double] = []
        if typical > 1e-6 { thresholds.append(typical * 1.6) }
        if calibration.mode == .homography {
            thresholds.append(2.46)
        } else if let metersPerPixel = calibration.metersPerPixel, metersPerPixel != 0 {
            thresholds.append(2.46 / metersPerPixel)
        }
        return thresholds.min()
    }

    static func rescueRawPeaks(_ filtered: [Candidate], rows: [AnkleRow], y: [Double], context: PeakContext) -> [Candidate] {
        let rawPeaks = PeakFinder.findPeaks(y, distance: context.peakDistance, prominence: context.rawProminence)
        let prominences = Dictionary(rawPeaks.map { ($0.index, $0.prominence) }, uniquingKeysWith: { first, _ in first })
        let smoothIndexes = Set(filtered.map(\.rowIndex))
        let gapFrames = max(context.minStepFrames + context.peakDistance, Int((Double(context.minStepFrames) * 1.8).rounded(.toNearestOrEven)))
        let largeStep = largeStepRescueThreshold(filtered, context.calibration)
        let calibration = context.calibration

        func needsRescue(_ previous: Candidate, _ following: Candidate) -> Bool {
            let gap = following.row.seqFrame - previous.row.seqFrame
            let movement = abs(trackPosition(following, calibration) - trackPosition(previous, calibration))
            return gap >= gapFrames || (largeStep.map { movement > $0 } ?? false)
        }

        func isValid(_ previous: Candidate, _ rescue: Candidate, _ following: Candidate) -> Bool {
            let previousPosition = trackPosition(previous, calibration)
            let followingPosition = trackPosition(following, calibration)
            let rescuePosition = trackPosition(rescue, calibration)
            let span = abs(followingPosition - previousPosition)
            let between: Bool
            let split: Bool
            if span <= 1e-6 {
                between = true
                split = true
            } else {
                let margin = max(calibration.mode == .homography ? 0.20 : 20.0, span * 0.25)
                between = min(previousPosition, followingPosition) - margin <= rescuePosition
                    && rescuePosition <= max(previousPosition, followingPosition) + margin
                split = min(abs(rescuePosition - previousPosition), abs(followingPosition - rescuePosition)) >= span * 0.25
            }
            let height = rescue.ankle.y >= min(previous.ankle.y, following.ankle.y) - context.rawProminence
            return validTouchdownConf(rescue.ankle.conf, 0.50) && rescue.prominence >= context.rawProminence
                && between && height && split
        }

        var rescued: [Candidate] = []
        for pair in zip(filtered, filtered.dropFirst()) {
            let (previous, following) = pair
            rescued.append(previous)
            guard needsRescue(previous, following) else { continue }
            var best: Candidate?
            for peak in rawPeaks.map(\.index) {
                guard !smoothIndexes.contains(peak), previous.rowIndex < peak, peak < following.rowIndex,
                      peak - previous.rowIndex >= context.minTouchdownGapFrames,
                      following.rowIndex - peak >= context.minTouchdownGapFrames,
                      let rescue = candidate(rows, calibration, peak, prominences[peak] ?? 0, "raw_rescue"),
                      isValid(previous, rescue, following) else { continue }
                if best == nil || Candidate.isBetter(rescue, than: best!) { best = rescue }
            }
            if let best { rescued.append(best) }
        }
        if let last = filtered.last { rescued.append(last) }
        return stableSorted(rescued) { $0.rowIndex < $1.rowIndex }
    }

    static func dedupeShortContacts(_ candidates: [Candidate], context: PeakContext) -> [Candidate] {
        guard candidates.count >= 2 else { return candidates }
        let calibration = context.calibration
        let positions = candidates.map { trackPosition($0, calibration) }
        let lengths = (1..<positions.count).map { abs(positions[$0] - positions[$0 - 1]) }
        let typical = lengths.isEmpty ? 0 : nanMedian(lengths)
        let absolute: Double?
        if calibration.mode == .homography {
            absolute = 0.60
        } else if let metersPerPixel = calibration.metersPerPixel, metersPerPixel != 0 {
            absolute = 0.60 / metersPerPixel
        } else {
            absolute = nil
        }
        let shortStep = max(absolute ?? 20.0, typical * 0.35)
        let shortGap = max(context.minTouchdownGapFrames, Int((context.fps / 5.0).rounded(.toNearestOrEven)))
        var deduped: [Candidate] = []
        for candidate in candidates {
            guard let previous = deduped.last else { deduped.append(candidate); continue }
            let gap = candidate.row.seqFrame - previous.row.seqFrame
            let movement = abs(trackPosition(candidate, calibration) - trackPosition(previous, calibration))
            if movement < shortStep || (gap < shortGap && movement < shortStep) {
                if Candidate.isBetter(candidate, than: previous) { deduped[deduped.count - 1] = candidate }
            } else {
                deduped.append(candidate)
            }
        }
        return deduped
    }

    /// `_apply_alternating_foot_labels`.
    static func alternatingFootLabels(_ candidates: [Candidate], rows: [AnkleRow], peakDistance: Int) -> [Candidate] {
        guard !candidates.isEmpty else { return candidates }
        let radius = max(1, peakDistance / 3)
        let votes: [Side?] = candidates.map { candidate in
            let low = max(0, candidate.rowIndex - radius), high = min(rows.count - 1, candidate.rowIndex + radius)
            let left = rows[low...high].filter { $0.lowerFoot == .left }.count
            let right = (high - low + 1) - left
            return left > right ? .left : right > left ? .right : nil
        }
        let frames = candidates.map(\.row.seqFrame)
        let regular = regularStepGap(frames)
        var labels = [votes[0] ?? candidates[0].foot]
        for (previous, frame) in zip(frames, frames.dropFirst()) {
            let multiple = gapStepMultiple(Double(frame - previous), regular)
            labels.append(multiple.isMultiple(of: 2) ? labels[labels.count - 1] : labels[labels.count - 1].other)
        }
        var agree = 0, disagree = 0
        for (label, vote) in zip(labels, votes) {
            guard let vote else { continue }
            if label == vote { agree += 1 } else { disagree += 1 }
        }
        if disagree - agree >= 2 { labels = labels.map(\.other) }
        return zip(candidates, labels).map { var c = $0; c.foot = $1; return c }
    }

    static func regularStepGap(_ frames: [Int]) -> Double {
        let gaps = zip(frames, frames.dropFirst()).map { Double($1 - $0) }
        guard !gaps.isEmpty else { return 0 }
        let first = Array(gaps.prefix(3))
        let shortest = first.min()!
        return median(first.filter { $0 <= 2.0 * shortest })
    }

    static func gapStepMultiple(_ gap: Double, _ regular: Double) -> Int {
        guard regular > 0 else { return 1 }
        let ratio = gap / regular
        for (multiple, low, high) in [(3, 2.75, 3.5), (2, 1.75, 2.5)] where low <= ratio && ratio < high {
            return multiple
        }
        return 1
    }

    /// `_inherit_foot_labels_across_cameras`.
    static func inheritFootLabelsAcrossCameras(_ events: [Event]) -> [Event] {
        var aligned = stableSorted(events) { $0.seqFrame < $1.seqFrame }
        var previousFoot: Side?
        var start = 0
        while start < aligned.count {
            var end = start + 1
            while end < aligned.count, aligned[end].cam == aligned[start].cam { end += 1 }
            if let previousFoot, aligned[start].foot == previousFoot {
                for index in start..<end { aligned[index].foot = aligned[index].foot.other }
            }
            previousFoot = aligned[end - 1].foot
            start = end
        }
        return aligned
    }

    /// `add_global_cadence`: steps per minute over the whole tracked stream.
    static func globalCadence(_ events: [Event], rows: [AnkleRow]) -> Double? {
        guard !events.isEmpty, !rows.isEmpty else { return nil }
        let sorted = stableSorted(rows) { $0.seqFrame < $1.seqFrame }
        let duration = sorted[sorted.count - 1].seqTimeS - sorted[0].seqTimeS
        return duration > 0 ? Double(events.count) / duration * 60.0 : nil
    }
}

// MARK: - Contacts (contact_validation.py, refresh.py, contact_reselect.py)

extension ServerStepAnalysis {
    static let contactConfidenceThreshold = 0.50

    struct ValidationContext {
        var geometry: ServerHomography?
        var homography: ServerHomography?
        var worldYMin: Double?
        var worldYMax: Double?
        var groundCenter: Double?
        var groundTolerance: Double?
        var attachmentThresholds: [FootJoint: Double] = [:]
    }

    static func runwayLocal(_ x: Double, _ y: Double, _ geometry: ServerHomography?) -> (x: Double, y: Double)? {
        geometry.map { $0.transform(x, y) }
    }

    /// `_contact_validation_contexts`.
    static func contactValidationContexts(
        _ cameras: [Camera],
        events: [Event],
        rowsBySeq: [Int: AnkleRow],
        footContacts: [Int: FootContacts]
    ) -> [Int: ValidationContext] {
        var contexts: [Int: ValidationContext] = [:]
        var groundValues: [Int: [Double]] = [:]
        var attachment: [Int: [FootJoint: [Double]]] = [:]
        for (index, camera) in cameras.enumerated() {
            var context = ValidationContext(geometry: runwayGeometry(camera))
            if let source = camera.homographySource, let world = camera.homographyWorld, !source.isEmpty, !world.isEmpty {
                context.homography = ServerHomography(source: source, world: world)
            }
            if let world = camera.homographyWorld, !world.isEmpty {
                context.worldYMin = world.map(\.y).min()
                context.worldYMax = world.map(\.y).max()
            }
            contexts[index] = context
            groundValues[index] = []
            attachment[index] = [.heel: [], .bigToe: []]
        }
        for event in events {
            guard let row = rowsBySeq[event.seqFrame], let context = contexts[event.cam] else { continue }
            let ankle = row.ankle(event.foot)
            if let local = runwayLocal(ankle.x, ankle.y, context.geometry), -0.35 <= local.y, local.y <= 1.35 {
                groundValues[event.cam, default: []].append(local.y)
            }
        }
        for seq in footContacts.keys.sorted() {
            guard let row = rowsBySeq[seq], contexts[row.cam] != nil, let perSide = footContacts[seq] else { continue }
            for side in [Side.left, .right] {
                guard let joints = perSide[side] else { continue }
                let ankle = row.ankle(side)
                for joint in FootJoint.allCases {
                    guard let point = joints[joint], !(point.conf < contactConfidenceThreshold),
                          point.x.isFinite, point.y.isFinite else { continue }
                    let dx = point.x - ankle.x, dy = point.y - ankle.y
                    attachment[row.cam]?[joint]?.append((dx * dx + dy * dy).squareRoot())
                }
            }
        }
        for index in contexts.keys {
            let values = groundValues[index] ?? []
            if !values.isEmpty {
                let center = median(values)
                let mad = median(values.map { abs($0 - center) })
                contexts[index]?.groundCenter = center
                contexts[index]?.groundTolerance = max(0.65, 3.0 * mad)
            }
            for joint in FootJoint.allCases {
                let samples = attachment[index]?[joint] ?? []
                let p95 = samples.isEmpty ? 0 : percentile(samples, 95)
                contexts[index]?.attachmentThresholds[joint] = max(joint == .heel ? 12.0 : 18.0, p95 * 1.5)
            }
        }
        return contexts
    }

    struct FootCheck {
        var valid: Bool
        var runwayValid: Bool
        var groundBandValid: Bool
        var attachmentValid: Bool
        var reasons: [String]
    }

    /// `_validate_foot_contact`.
    static func validateFootContact(_ point: Point, _ joint: FootJoint, ankleX: Double, ankleY: Double, _ context: ValidationContext?) -> FootCheck {
        var reasons: [String] = []
        var runwayValid = true, groundBandValid = true, attachmentValid = true
        if let local = runwayLocal(point.x, point.y, context?.geometry) {
            runwayValid = withinRunwayQuad(local)
            if !runwayValid { reasons.append("outside_runway_quadrilateral") }
            if let center = context?.groundCenter, let tolerance = context?.groundTolerance {
                groundBandValid = abs(local.y - center) <= tolerance
                if !groundBandValid { reasons.append("outside_camera_ground_band") }
            }
        }
        let distance = hypot(point.x - ankleX, point.y - ankleY)
        let threshold = context?.attachmentThresholds[joint] ?? 12.0
        attachmentValid = distance <= threshold
        if !attachmentValid { reasons.append("foot_too_far_from_same_side_ankle") }
        if point.y < ankleY - max(5.0, threshold * 0.25) {
            attachmentValid = false
            reasons.append("foot_above_ankle_ground_level")
        }
        return FootCheck(valid: runwayValid && groundBandValid && attachmentValid, runwayValid: runwayValid,
                         groundBandValid: groundBandValid, attachmentValid: attachmentValid, reasons: reasons)
    }

    /// `_validate_homography_lateral`: whether a point's cross-track world Y is on the calibrated strip.
    static func homographyLateralValid(_ x: Double, _ y: Double, _ context: ValidationContext?) -> Bool {
        guard let homography = context?.homography else { return true }
        let worldY = homography.transform(x, y).y
        guard let low = context?.worldYMin, let high = context?.worldYMax else { return true }
        return low - 0.15 <= worldY && worldY <= high + 0.15
    }

    static func offHomographyStrip(_ x: Double, _ y: Double, _ context: ValidationContext?) -> Bool {
        guard context?.homography != nil else { return false }
        return !homographyLateralValid(x, y, context)
    }

    struct Contact {
        var joint: String
        var point: Point
        var selectionReason: String
        var heelValid: Bool
        var bigToeValid: Bool
        var runwayValid: Bool
        var attachmentValid: Bool
        var groundBandValid: Bool
        var rejectionReason: String
        var valid: Bool
    }

    /// `select_contact_point`.
    static func selectContactPoint(
        foot: Side,
        ankle: Point,
        contacts: FootContacts?,
        context: ValidationContext?,
        oppositeAnkle: Point?
    ) -> Contact {
        let selected = sameSideContact(foot: foot, ankle: ankle, contacts: contacts, context: context)
        return oppositeSideContact(foot: foot, selected: selected, contacts: contacts, context: context, oppositeAnkle: oppositeAnkle) ?? selected
    }

    static func sameSideContact(foot: Side, ankle: Point, contacts: FootContacts?, context: ValidationContext?) -> Contact {
        var validation: [(FootJoint, FootCheck)] = []
        let candidates = contacts?[foot] ?? [:]
        for joint in FootJoint.allCases {
            guard let candidate = candidates[joint] else {
                validation.append((joint, FootCheck(valid: false, runwayValid: false, groundBandValid: false, attachmentValid: false, reasons: ["point_missing"])))
                continue
            }
            guard candidate.x.isFinite, candidate.y.isFinite, candidate.conf.isFinite, candidate.conf >= contactConfidenceThreshold else {
                validation.append((joint, FootCheck(valid: false, runwayValid: false, groundBandValid: false, attachmentValid: false, reasons: ["confidence_below_0_50"])))
                continue
            }
            let check = validateFootContact(candidate, joint, ankleX: ankle.x, ankleY: ankle.y, context)
            validation.append((joint, check))
            if check.valid {
                return Contact(
                    joint: "\(foot.rawValue)_\(joint.rawValue)", point: candidate,
                    selectionReason: "\(joint.rawValue)_confidence_ge_0.50",
                    heelValid: validation.first { $0.0 == .heel }?.1.valid ?? false,
                    bigToeValid: validation.first { $0.0 == .bigToe }?.1.valid ?? false,
                    runwayValid: check.runwayValid, attachmentValid: check.attachmentValid,
                    groundBandValid: check.groundBandValid, rejectionReason: "", valid: true
                )
            }
        }
        // `_ankle_contact_result`: the ankle, if it is on the runway and the camera's ground band.
        var reasons: [String] = []
        var valid = true
        if let local = runwayLocal(ankle.x, ankle.y, context?.geometry) {
            let runway = withinRunwayQuad(local)
            if !runway { reasons.append("ankle_outside_runway_quadrilateral") }
            var ground = true
            if let center = context?.groundCenter, let tolerance = context?.groundTolerance {
                ground = abs(local.y - center) <= tolerance
            }
            if !ground { reasons.append("ankle_outside_camera_ground_band") }
            valid = runway && ground
        }
        let rejected = validation.filter { !$0.1.valid }
            .map { "\($0.0.rawValue):\($0.1.reasons.joined(separator: "|"))" }
            .joined(separator: ";")
        return Contact(
            joint: "\(foot.rawValue)_\(valid ? "ankle" : "invalid")", point: ankle,
            selectionReason: valid ? "heel_and_big_toe_rejected_or_unavailable__ankle_fallback" : "all_contact_candidates_rejected",
            heelValid: valid ? (validation.first { $0.0 == .heel }?.1.valid ?? false) : false,
            bigToeValid: valid ? (validation.first { $0.0 == .bigToe }?.1.valid ?? false) : false,
            runwayValid: valid, attachmentValid: valid, groundBandValid: valid,
            rejectionReason: rejected + (reasons.isEmpty ? "" : ";" + reasons.joined(separator: "|")),
            valid: valid
        )
    }

    /// `_opposite_side_contact`: the other foot's point when the chosen one is off the strip.
    static func oppositeSideContact(foot: Side, selected: Contact, contacts: FootContacts?, context: ValidationContext?, oppositeAnkle: Point?) -> Contact? {
        guard let oppositeAnkle, offHomographyStrip(selected.point.x, selected.point.y, context),
              oppositeAnkle.x.isFinite, oppositeAnkle.y.isFinite else { return nil }
        let other = foot.other
        let candidates = contacts?[other] ?? [:]
        for joint in FootJoint.allCases {
            guard let candidate = candidates[joint], candidate.x.isFinite, candidate.y.isFinite, candidate.conf.isFinite,
                  candidate.conf >= contactConfidenceThreshold, candidate.y > selected.point.y else { continue }
            let check = validateFootContact(candidate, joint, ankleX: oppositeAnkle.x, ankleY: oppositeAnkle.y, context)
            guard check.valid, !offHomographyStrip(candidate.x, candidate.y, context) else { continue }
            var contact = selected
            contact.joint = "\(other.rawValue)_\(joint.rawValue)"
            contact.point = candidate
            contact.selectionReason = "\(selected.joint)_off_runway_strip__opposite_side_\(joint.rawValue)"
            contact.runwayValid = check.runwayValid
            contact.attachmentValid = check.attachmentValid
            contact.groundBandValid = check.groundBandValid
            contact.rejectionReason = ""
            contact.valid = true
            return contact
        }
        return nil
    }

    static func apply(_ contact: Contact, to event: inout Event) {
        event.contactJoint = contact.joint
        event.contactX = contact.point.x
        event.contactY = contact.point.y
        event.contactConf = contact.point.conf
        event.contactSelectionReason = contact.selectionReason
        event.heelValid = contact.heelValid
        event.bigToeValid = contact.bigToeValid
        event.runwayValid = contact.runwayValid
        event.attachmentValid = contact.attachmentValid
        event.groundBandValid = contact.groundBandValid
        event.contactRejectionReason = contact.rejectionReason
        event.contactValid = contact.valid
    }

    /// `_rederive_corrected_event`: (event, rejected).
    static func rederive(
        _ event: Event,
        rowsBySeq: [Int: AnkleRow],
        calibrations: [Calibration],
        footContacts: [Int: FootContacts],
        contexts: [Int: ValidationContext],
        previousPositions: inout [Int: Double]
    ) -> (Event, Bool) {
        guard let row = rowsBySeq[event.seqFrame] else { return (event, false) }
        var updated = event
        let ankle = row.ankle(event.foot)
        let calibration = row.cam < calibrations.count ? calibrations[row.cam] : calibrations.first
        let contact = selectContactPoint(
            foot: event.foot, ankle: ankle, contacts: footContacts[event.seqFrame],
            context: contexts[row.cam], oppositeAnkle: row.ankle(event.foot.other)
        )
        updated.ankle = ankle
        apply(contact, to: &updated)
        guard contact.valid else { return (updated, true) }
        let position = calibration.map { $0.project(contact.point.x, contact.point.y) }
        let previous = previousPositions[row.cam]
        if calibration?.mode == .homography {
            updated.stepLengthPx = nil
            updated.stepLengthM = previous.flatMap { p in position.map { abs($0 - p) } }
        } else {
            updated.stepLengthPx = previous.flatMap { p in position.map { abs($0 - p) } }
            updated.stepLengthM = updated.stepLengthPx.flatMap { px in calibration?.metersPerPixel.map { px * $0 } }
        }
        if let position { previousPositions[row.cam] = position }
        updated.origFrame = row.origFrame
        updated.timeS = row.timeS
        updated.seqTimeS = row.seqTimeS
        updated.cam = row.cam
        updated.trackPositionPx = calibration?.mode == .homography ? nil : position
        if let world = calibration?.world(contact.point.x, contact.point.y) {
            updated.worldX = world.x
            updated.worldY = world.y
        } else {
            updated.worldX = nil
            updated.worldY = nil
        }
        return (updated, false)
    }

    /// `reselect_high_contacts`.
    static func reselectHighContacts(
        _ events: inout [Event],
        rowsBySeq: [Int: AnkleRow],
        footContacts: [Int: FootContacts],
        contexts: [Int: ValidationContext]
    ) {
        let order = events.indices.sorted { events[$0].seqFrame < events[$1].seqFrame }
        var byCamera: [Int: [Int]] = [:]
        var cameraOrder: [Int] = []
        for index in order {
            let cam = events[index].cam
            if byCamera[cam] == nil { cameraOrder.append(cam) }
            byCamera[cam, default: []].append(index)
        }
        for cam in cameraOrder {
            let indexes = byCamera[cam]!
            let gaps = indexes.compactMap { index -> Double? in
                let event = events[index]
                guard event.contactJoint.hasSuffix("heel") || event.contactJoint.hasSuffix("big_toe") else { return nil }
                let gap = event.contactY - event.ankle.y
                return gap.isFinite && gap > 0 ? gap : nil
            }
            guard !gaps.isEmpty, indexes.count >= 3 else { continue }
            let threshold = max(3.0, 0.5 * median(gaps))
            let original = indexes.map { (events[$0].contactX, events[$0].contactY) }
            for position in 1..<(indexes.count - 1) {
                let (x0, y0) = original[position - 1], (x1, y1) = original[position + 1]
                let expected: Double
                if abs(x1 - x0) < 1e-6 {
                    expected = (y0 + y1) / 2.0
                } else {
                    let ratio = min(max((original[position].0 - x0) / (x1 - x0), 0.0), 1.0)
                    expected = y0 + ratio * (y1 - y0)
                }
                guard expected - original[position].1 > threshold else { continue }
                let event = events[indexes[position]]
                var found: (Int, FootJoint, Point)?
                search: for offset in [1, -1, 2, -2] {
                    let frame = event.seqFrame + offset
                    guard let row = rowsBySeq[frame], row.cam == cam else { continue }
                    let ankle = row.ankle(event.foot)
                    let candidates = footContacts[frame]?[event.foot] ?? [:]
                    for joint in FootJoint.allCases {
                        guard let candidate = candidates[joint], candidate.x.isFinite, candidate.y.isFinite, candidate.conf.isFinite,
                              candidate.conf >= contactConfidenceThreshold, abs(candidate.y - expected) <= threshold,
                              validateFootContact(candidate, joint, ankleX: ankle.x, ankleY: ankle.y, contexts[cam]).valid else { continue }
                        found = (offset, joint, candidate)
                        break search
                    }
                }
                guard let (offset, joint, candidate) = found else { continue }
                let index = indexes[position]
                events[index].contactJoint = "\(event.foot.rawValue)_\(joint.rawValue)"
                events[index].contactX = candidate.x
                events[index].contactY = candidate.y
                events[index].contactConf = candidate.conf
                events[index].contactSelectionReason = "\(event.contactSelectionReason)__high_vs_neighbour_steps__frame_\(offset >= 0 ? "+" : "")\(offset)_\(joint.rawValue)"
                events[index].contactValid = true
            }
        }
    }
}

// MARK: - Positions (homography_events.py)

extension ServerStepAnalysis {
    static func appendRejectionReason(_ event: inout Event, _ reason: String) {
        let joined = "\(event.contactRejectionReason);\(reason)"
        event.contactRejectionReason = String(joined.drop(while: { $0 == ";" }).reversed().drop(while: { $0 == ";" }).reversed())
    }

    /// `_recompute_contact_event_metrics` (passes 1-5) on events in stream order.
    static func recomputeContactEventMetrics(_ events: inout [Event], calibrations: [Calibration], contexts: [Int: ValidationContext]) {
        // Pass 1: project contacts; per-camera and cross-camera step lengths.
        var previousByCamera: [Int: Double] = [:]
        var previousGlobal: Double?
        for index in events.indices {
            let cam = events[index].cam
            let calibration = cam < calibrations.count ? calibrations[cam] : nil
            let previous = previousByCamera[cam]
            let (x, y) = (events[index].contactX, events[index].contactY)
            let track = calibration.map { $0.project(x, y) }
            events[index].trackPositionPx = calibration?.mode == .homography ? nil : track
            events[index].worldX = nil
            events[index].worldY = nil
            events[index].stepLengthPx = nil
            events[index].stepLengthM = nil
            if let calibration, calibration.mode == .homography, let world = calibration.world(x, y) {
                events[index].rawWorldX = world.x
                events[index].rawWorldY = world.y
                events[index].homographyYInterpolated = false
                let lateral = homographyLateralValid(x, y, contexts[cam])
                events[index].homographyLateralValid = lateral
                if lateral {
                    events[index].worldX = world.x
                    events[index].worldY = world.y
                    events[index].stepLengthM = previous.map { abs(world.x - $0) }
                }
            } else if let previous, let track {
                events[index].stepLengthPx = abs(track - previous)
                events[index].stepLengthM = calibration?.metersPerPixel.map { abs(track - previous) * $0 }
            }
            var global: Double?
            if let calibration {
                if calibration.mode == .homography, let worldX = events[index].worldX {
                    global = calibration.cameraOffsetM + worldX - (calibration.worldXMin ?? 0)
                } else if calibration.mode == .line, let track, let metersPerPixel = calibration.metersPerPixel {
                    global = calibration.cameraOffsetM + track * metersPerPixel
                }
            }
            if let global {
                if events[index].stepLengthM == nil, let previousGlobal {
                    events[index].stepLengthM = abs(global - previousGlobal)
                }
                previousGlobal = global
            }
            if let track { previousByCamera[cam] = track }
        }

        let homographyCameras = calibrations.indices.filter { calibrations[$0].mode == .homography }
        // Pass 2: a cross-track jump against both neighbours.
        for cam in homographyCameras {
            let indexes = events.indices.filter { events[$0].cam == cam && events[$0].worldY != nil }
            let original = indexes.map { events[$0].worldY! }
            guard indexes.count >= 3 else { continue }
            for position in 1..<(indexes.count - 1) {
                let expected = median([original[position - 1], original[position + 1]])
                guard abs(original[position] - expected) > 0.25 else { continue }
                let index = indexes[position]
                events[index].homographyLateralValid = false
                events[index].worldX = nil
                events[index].worldY = nil
                events[index].stepLengthM = nil
                appendRejectionReason(&events[index], "homography_lateral_temporal_jump")
            }
        }
        // Pass 3: keep a rejected point's forward X; Y from the neighbours or the strip.
        for cam in homographyCameras {
            let indexes = events.indices.filter { events[$0].cam == cam }
            let valid = indexes.indices.filter { events[indexes[$0]].worldY != nil }
            for position in indexes.indices where events[indexes[position]].worldY == nil {
                let index = indexes[position]
                guard let rawX = events[index].rawWorldX else { continue }
                let before = valid.last { $0 < position }.map { events[indexes[$0]] }
                let after = valid.first { $0 > position }.map { events[indexes[$0]] }
                var reason = "homography_y_interpolated"
                let estimated: Double
                if let before, let after {
                    let span = after.worldX! - before.worldX!
                    let ratio = abs(span) > 1e-6 ? (rawX - before.worldX!) / span : 0.5
                    estimated = before.worldY! + ratio * (after.worldY! - before.worldY!)
                } else if let before {
                    estimated = before.worldY!
                } else if let after {
                    estimated = after.worldY!
                } else {
                    guard let rawY = events[index].rawWorldY else { continue }
                    if let low = contexts[cam]?.worldYMin, let high = contexts[cam]?.worldYMax {
                        estimated = min(max(rawY, low), high)
                    } else {
                        estimated = rawY
                    }
                    reason = "homography_y_clamped_to_strip"
                }
                events[index].worldX = rawX
                events[index].worldY = estimated
                events[index].homographyLateralValid = true
                events[index].homographyYInterpolated = true
                appendRejectionReason(&events[index], reason)
            }
        }
        // Pass 4: flag an implausible speed from the previous step (never removes it).
        for cam in homographyCameras {
            let indexes = events.indices.filter { events[$0].cam == cam && events[$0].worldX != nil }
            guard indexes.count >= 2 else { continue }
            let speeds: [Double?] = zip(indexes, indexes.dropFirst()).map { previous, current in
                let dt = events[current].timeS - events[previous].timeS
                let dx = events[current].worldX! - events[previous].worldX!
                return dt > 0 ? abs(dx / dt) : nil
            }
            let valid = speeds.compactMap { $0 }
            guard !valid.isEmpty else { continue }
            let medianSpeed = median(valid)
            for position in 1..<indexes.count {
                guard let speed = speeds[position - 1] else { continue }
                if speed <= 13.0 && abs(speed - medianSpeed) <= 2.5 * medianSpeed { continue }
                appendRejectionReason(&events[indexes[position]], "homography_velocity_implausible")
            }
        }
        // Pass 5: step lengths again, with world X clamped to the calibrated span.
        var previousGlobalWorldX: Double?
        for index in events.indices {
            let cam = events[index].cam
            guard cam < calibrations.count, calibrations[cam].mode == .homography else { continue }
            let calibration = calibrations[cam]
            events[index].stepLengthM = nil
            guard let local = events[index].worldX else { continue }
            let low = calibration.worldXMin ?? 0
            var clamped = local
            if local < low {
                clamped = low
            } else if let high = calibration.worldXMax, local > high {
                clamped = high
            }
            if clamped != local { appendRejectionReason(&events[index], "world_x_clamped_to_calibrated_range") }
            let global = calibration.cameraOffsetM + clamped - low
            if let previousGlobalWorldX { events[index].stepLengthM = abs(global - previousGlobalWorldX) }
            previousGlobalWorldX = global
        }
    }
}

// MARK: - numpy helpers

extension ServerStepAnalysis {
    static func stableSorted<T>(_ values: [T], by less: (T, T) -> Bool) -> [T] {
        values.enumerated().sorted { less($0.element, $1.element) || (!less($1.element, $0.element) && $0.offset < $1.offset) }
            .map(\.element)
    }

    /// Python's tuple `>`: the first unequal element decides.
    static func pythonTupleGreater(_ lhs: [Double], _ rhs: [Double]) -> Bool {
        for (a, b) in zip(lhs, rhs) where !(a == b) { return a > b }
        return lhs.count > rhs.count
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return .nan }
        if values.contains(where: \.isNaN) { return .nan }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }

    static func nanMedian(_ values: [Double]) -> Double {
        median(values.filter { !$0.isNaN })
    }

    /// np.percentile, linear interpolation.
    static func percentile(_ values: [Double], _ q: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        if values.contains(where: \.isNaN) { return .nan }
        let sorted = values.sorted()
        let rank = Double(sorted.count - 1) * q / 100
        let lower = Int(rank.rounded(.down)), upper = Int(rank.rounded(.up))
        let fraction = rank - Double(lower)
        return sorted[lower] + (sorted[upper] - sorted[lower]) * fraction
    }

    static func nanPercentile(_ values: [Double], _ q: Double) -> Double {
        percentile(values.filter { !$0.isNaN }, q)
    }
}

/// scipy.signal `butter(4, 6 / (fps / 2))` and `filtfilt`, as touchdown.py
/// `_lowpass_touchdown_signal` uses them.
enum ButterworthLowPass {
    static func touchdownSignal(_ values: [Double], fps: Double) -> [Double] {
        guard values.count >= 13 else { return values }
        let nyquist = fps / 2
        guard 6.0 < nyquist else { return values }
        let (b, a) = coefficients(order: 4, normalizedCutoff: 6.0 / nyquist)
        return filtfilt(b, a, values) ?? values
    }

    struct Complex {
        var re: Double
        var im: Double
        static func + (l: Complex, r: Complex) -> Complex { Complex(re: l.re + r.re, im: l.im + r.im) }
        static func - (l: Complex, r: Complex) -> Complex { Complex(re: l.re - r.re, im: l.im - r.im) }
        static func * (l: Complex, r: Complex) -> Complex {
            Complex(re: l.re * r.re - l.im * r.im, im: l.re * r.im + l.im * r.re)
        }
        static func / (l: Complex, r: Complex) -> Complex {
            let d = r.re * r.re + r.im * r.im
            return Complex(re: (l.re * r.re + l.im * r.im) / d, im: (l.im * r.re - l.re * r.im) / d)
        }
    }

    /// scipy `butter(order, Wn)`: buttap -> lp2lp_zpk -> bilinear_zpk (fs = 2) -> zpk2tf.
    static func coefficients(order: Int, normalizedCutoff: Double) -> (b: [Double], a: [Double]) {
        let poles = stride(from: -order + 1, to: order, by: 2).map { m -> Complex in
            let angle = Double.pi * Double(m) / Double(2 * order)
            return Complex(re: -cos(angle), im: -sin(angle))
        }
        let fs = 2.0
        let warped = 2 * fs * tan(Double.pi * normalizedCutoff / fs)
        let analog = poles.map { Complex(re: $0.re * warped, im: $0.im * warped) }
        var gain = pow(warped, Double(order))
        let fs2 = Complex(re: 2 * fs, im: 0)
        let digital = analog.map { (fs2 + $0) / (fs2 - $0) }
        var denominator = Complex(re: 1, im: 0)
        for pole in analog { denominator = denominator * (fs2 - pole) }
        gain *= (Complex(re: 1, im: 0) / denominator).re
        let zeros = [Complex](repeating: Complex(re: -1, im: 0), count: order)
        let b = poly(zeros).map { $0.re * gain }
        let a = poly(digital).map(\.re)
        return (b, a)
    }

    /// np.poly: coefficients from roots by successive convolution.
    static func poly(_ roots: [Complex]) -> [Complex] {
        var coefficients = [Complex(re: 1, im: 0)]
        for root in roots {
            var next = [Complex](repeating: Complex(re: 0, im: 0), count: coefficients.count + 1)
            for (index, value) in coefficients.enumerated() {
                next[index] = next[index] + value
                next[index + 1] = next[index + 1] - value * root
            }
            coefficients = next
        }
        return coefficients
    }

    /// scipy `filtfilt(b, a, x)` with its defaults (odd padding of 3 * max(len(a), len(b))).
    static func filtfilt(_ b: [Double], _ a: [Double], _ x: [Double]) -> [Double]? {
        let padLength = 3 * max(a.count, b.count)
        guard x.count > padLength else { return nil }
        let first = x[0], last = x[x.count - 1]
        let left = (1...padLength).reversed().map { 2 * first - x[$0] }
        let right = (1...padLength).map { 2 * last - x[x.count - 1 - $0] }
        let extended = left + x + right
        let zi = lfilterZi(b, a)
        let forward = lfilter(b, a, extended, zi: zi.map { $0 * extended[0] })
        let reversed = Array(forward.reversed())
        let backward = Array(lfilter(b, a, reversed, zi: zi.map { $0 * reversed[0] }).reversed())
        return Array(backward[padLength..<(backward.count - padLength)])
    }

    /// scipy `lfilter_zi`: solve (I - companion(a).T) zi = b[1:] - a[1:] * b[0].
    static func lfilterZi(_ b: [Double], _ a: [Double]) -> [Double] {
        let n = a.count - 1
        var matrix = [[Double]](repeating: [Double](repeating: 0, count: n), count: n)
        for row in 0..<n {
            for column in 0..<n {
                var companionT = 0.0
                if column == 0 { companionT = -a[row + 1] }
                if row + 1 == column { companionT = 1 }
                matrix[row][column] = (row == column ? 1 : 0) - companionT
            }
        }
        let target = (1...n).map { b[$0] - a[$0] * b[0] }
        var rows = matrix.enumerated().map { $0.element + [target[$0.offset]] }
        for column in 0..<n {
            let pivot = (column..<n).max { abs(rows[$0][column]) < abs(rows[$1][column]) }!
            rows.swapAt(column, pivot)
            let scale = rows[column][column]
            for k in column...n { rows[column][k] /= scale }
            for row in 0..<n where row != column {
                let factor = rows[row][column]
                for k in column...n { rows[row][k] -= factor * rows[column][k] }
            }
        }
        return rows.map { $0[n] }
    }

    /// scipy `lfilter` (direct form II transposed, a[0] == 1).
    static func lfilter(_ b: [Double], _ a: [Double], _ x: [Double], zi: [Double]) -> [Double] {
        var z = zi
        let order = b.count
        var out: [Double] = []
        out.reserveCapacity(x.count)
        for value in x {
            let y = z[0] + b[0] * value
            for n in 0..<(order - 2) { z[n] = z[n + 1] + value * b[n + 1] - y * a[n + 1] }
            z[order - 2] = value * b[order - 1] - y * a[order - 1]
            out.append(y)
        }
        return out
    }
}

/// scipy.signal `find_peaks(x, distance=, prominence=)`.
enum PeakFinder {
    struct Peak: Equatable {
        var index: Int
        var prominence: Double
    }

    static func findPeaks(_ x: [Double], distance: Int, prominence minimum: Double) -> [Peak] {
        var peaks = localMaxima(x)
        if distance > 1, !peaks.isEmpty {
            let keep = selectByDistance(peaks, priority: peaks.map { x[$0] }, distance: Double(distance))
            peaks = zip(peaks, keep).filter(\.1).map(\.0)
        }
        return peaks.compactMap { peak in
            let value = prominence(x, peak)
            return value >= minimum ? Peak(index: peak, prominence: value) : nil
        }
    }

    /// `_local_maxima_1d`: plateaus count once, at their middle.
    static func localMaxima(_ x: [Double]) -> [Int] {
        var midpoints: [Int] = []
        guard x.count >= 3 else { return midpoints }
        var i = 1
        let iMax = x.count - 1
        while i < iMax {
            if x[i - 1] < x[i] {
                var ahead = i + 1
                while ahead < iMax && x[ahead] == x[i] { ahead += 1 }
                if x[ahead] < x[i] {
                    midpoints.append((i + ahead - 1) / 2)
                    i = ahead
                }
            }
            i += 1
        }
        return midpoints
    }

    /// `_select_by_peak_distance`: higher peaks first remove their close neighbours.
    static func selectByDistance(_ peaks: [Int], priority: [Double], distance: Double) -> [Bool] {
        var keep = [Bool](repeating: true, count: peaks.count)
        let order = priority.indices.sorted { priority[$0] != priority[$1] ? priority[$0] < priority[$1] : $0 < $1 }
        let span = Int(distance.rounded(.up))
        for j in order.reversed() where keep[j] {
            var k = j - 1
            while k >= 0 && peaks[j] - peaks[k] < span { keep[k] = false; k -= 1 }
            k = j + 1
            while k < peaks.count && peaks[k] - peaks[j] < span { keep[k] = false; k += 1 }
        }
        return keep
    }

    /// `_peak_prominences` with no window.
    static func prominence(_ x: [Double], _ peak: Int) -> Double {
        var leftMin = x[peak]
        var i = peak
        while i >= 0 && x[i] <= x[peak] {
            if x[i] < leftMin { leftMin = x[i] }
            i -= 1
        }
        var rightMin = x[peak]
        i = peak
        while i < x.count && x[i] <= x[peak] {
            if x[i] < rightMin { rightMin = x[i] }
            i += 1
        }
        return x[peak] - max(leftMin, rightMin)
    }
}
