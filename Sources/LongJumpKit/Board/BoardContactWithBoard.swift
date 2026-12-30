import Foundation

extension BoardDetector {
    /// detection._PlantedFoot: one foot's last support before the flight and how near the board it stood.
    private struct PlantedFoot {
        var side: Side
        var contact: Int
        var toeOff: Int
        var touchesBoard: Bool
        var boardDistance: Double

        /// Python tuple comparison of (touches_board, -board_distance, toe_off, side, contact): the more
        /// plausible take-off foot is larger.
        func isMorePlausible(than other: PlantedFoot) -> Bool {
            if touchesBoard != other.touchesBoard { return touchesBoard }
            if boardDistance != other.boardDistance { return boardDistance < other.boardDistance }
            if toeOff != other.toeOff { return toeOff > other.toeOff }
            if side != other.side { return side.rawValue > other.side.rawValue }
            return contact > other.contact
        }
    }

    /// detection.find_board_contact_with_board: classify the toe-centre TD/TO interval against the
    /// board, or against the line alone without a mask.  Toe-centre speed owns timing; board proximity
    /// selects the support side and the position.
    public static func findBoardContactWithBoard(
        track: PoseTrack,
        flightStart: Int,
        boardMask: BinaryMask?,
        takeoffLine: TakeoffLine? = nil,
        pitSide: Side = .left,
        rule: BoardContactRule = BoardContactRule()
    ) -> BoardContactAssessment {
        let none = BoardContactAssessment(footSide: nil, boardContactIndex: nil, toeOffIndex: nil)
        guard let distance = distanceToBoard(boardMask, takeoffLine) else { return none }
        var chosen: PlantedFoot?
        for side in Side.allCases {
            guard let foot = plantedFoot(track, side, flightStart: flightStart, distance: distance, rule: rule) else {
                continue
            }
            if chosen == nil || foot.isMorePlausible(than: chosen!) { chosen = foot }
        }
        guard let foot = chosen else { return none }
        var assessment = BoardContactAssessment(
            footSide: foot.side, boardContactIndex: foot.contact, toeOffIndex: foot.toeOff,
            minBoardDistancePx: foot.boardDistance
        )
        let position: TakeoffPosition = foot.touchesBoard ? .onBoard : .beforeBoard
        guard let takeoffLine else {
            assessment.takeoffPosition = position
            return assessment
        }
        guard let nearest = toeClearance(track, foot, takeoffLine, pitSide) else { return assessment }
        assessment.minToeClearancePx = nearest.clearance
        assessment.clearanceFrameIndex = nearest.index
        assessment.toeOverLine = nearest.clearance < 0
        assessment.takeoffPosition =
            nearest.clearance < 0 ? .overLine : (boardMask == nil ? .beforeLine : position)
        return assessment
    }

    /// detection._distance_to_board: image distance (px) of a point to the board, or to the take-off line
    /// without a board; nil with neither.
    private static func distanceToBoard(
        _ mask: BinaryMask?, _ line: TakeoffLine?
    ) -> ((SIMD2<Double>) -> Double)? {
        if let mask {
            var outside = mask
            for i in outside.data.indices { outside.data[i] = outside.data[i] != 0 ? 0 : 1 }
            let distance = ImageOps.distanceTransformL2x5(outside)
            return { p in
                let column = min(max(PyRound.toInt(p.x), 0), distance.width - 1)
                let row = min(max(PyRound.toInt(p.y), 0), distance.height - 1)
                return Double(distance[column, row])
            }
        }
        guard let line else { return nil }
        let edge = line.bottom - line.top
        return { p in
            let delta = p - line.top
            let along = (delta.x * edge.x + delta.y * edge.y) / (edge.x * edge.x + edge.y * edge.y)
            let away = delta - min(max(along, 0), 1) * edge
            return (away.x * away.x + away.y * away.y).squareRoot()
        }
    }

    /// detection._stance_points: a foot's visible joints, frame by frame, `toeOff` included.
    private static func stancePoints(
        _ track: PoseTrack, _ side: Side, _ contact: Int, _ toeOff: Int, _ joints: [String]
    ) -> [(index: Int, point: SIMD2<Double>)] {
        guard contact <= toeOff else { return [] }
        return (contact...toeOff).flatMap { index in
            joints.map { (index, DistanceMeasurement.jointPoint(track, "\(side.rawValue)_\($0)", index)) }
        }.filter { $0.1.x.isFinite && $0.1.y.isFinite }
    }

    /// detection._planted_foot.
    private static func plantedFoot(
        _ track: PoseTrack, _ side: Side, flightStart: Int, distance: (SIMD2<Double>) -> Double,
        rule: BoardContactRule
    ) -> PlantedFoot? {
        let speed = track.toeCenterSpeed2DPerS(side, smoothing: rule.speedSmoothing)
        guard let contact = JumpEventDetection.selectBoardContactFromSpeed(speed, flightStart: flightStart, rule: rule).index,
              let toeOff = JumpEventDetection.supportRunFromSpeed(
                  speed, flightStart: flightStart, threshold: rule.toeOffMaxStillSpeedPerS, rule: rule)?.end
        else { return nil }
        let heights = track.boxHeights
        var foot = PlantedFoot(side: side, contact: contact, toeOff: toeOff, touchesBoard: false, boardDistance: .infinity)
        for (index, point) in stancePoints(track, side, contact, toeOff, ["heel", "big_toe", "small_toe"]) {
            let away = distance(point)
            foot.boardDistance = min(foot.boardDistance, away)
            if away <= rule.boardDistanceRatio * heights[index] { foot.touchesBoard = true }
        }
        return foot
    }

    /// detection._toe_clearance: the smallest px from a toe to the line and its track index (the earliest
    /// of equally near ones); negative is over the line.
    private static func toeClearance(
        _ track: PoseTrack, _ foot: PlantedFoot, _ line: TakeoffLine, _ pitSide: Side
    ) -> (clearance: Double, index: Int)? {
        stancePoints(track, foot.side, foot.contact, foot.toeOff, ["big_toe", "small_toe"])
            .map { index, p in (pitSide == .left ? p.x - line.x(atY: p.y) : line.x(atY: p.y) - p.x, index) }
            .min { $0 < $1 }
    }
}
