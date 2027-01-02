extension JumpEventDetection {

    /// Index of the sand touchdown from the bbox bottom y2: the deceleration peak
    /// (detection.find_sand_landing).  nil also where the Python would raise (no finite apex /
    /// steepest descent).
    public static func findSandLanding(
        bottomY: [Double],
        flight: Range<Int>,
        boxHeights: [Double],
        fps: Double,
        rule: SandLandingRule = SandLandingRule()
    ) -> Int? {
        let y2 = NP.fillNaN(bottomY)
        let smoothed = NP.medianFilterNearest(y2, size: rule.smoothing)
        let flightEnd = flight.upperBound
        guard let apex = apexIndex(smoothed, flight) else { return nil }
        let descent = NP.diff(smoothed)
        let searchEnd = Swift.min(flightEnd + rule.descentSearchAfterFlight, descent.count)
        guard let steepestOffset = NP.nanArgmax(pySlice(descent, apex, searchEnd)) else { return nil }
        let steepest = apex + steepestOffset
        let searchStart = Swift.max(steepest, flightEnd - rule.searchBeforeFlightEnd)

        let bodyHeight = NP.nanMedian(pySlice(boxHeights, flight.lowerBound, flightEnd))
        let speed = descent.map { $0 * fps / bodyHeight }
        var still: Int?
        let lastStart = speed.count - rule.stillFrames + 1
        if searchStart < lastStart {
            for index in searchStart..<lastStart
            where speed[index..<(index + rule.stillFrames)].allSatisfy({ $0 < rule.stillSpeedHeightsPerS }) {
                still = index
                break
            }
        }
        guard let still else { return nil }

        let feetY2 = NP.medianFilterNearest(y2, size: rule.decelerationSmoothing)
        let acceleration = NP.diff(NP.diff(feetY2))
        let first = searchStart - 1
        let last = Swift.min(still + 1, acceleration.count)
        if last <= first { return nil }
        var stops = pySlice(acceleration, first, last)
        let ahead = Swift.max(1, PyRound.toInt(rule.fallLeftS * fps))
        let stopped = stops.indices.map { offset in
            let landing = first + offset + 2
            let lowest = pySlice(feetY2, landing, landing + ahead + 1).max() ?? .nan
            return lowest - feetY2[landing] <= rule.maxFallLeftHeights * bodyHeight
        }
        if stopped.contains(true) {
            for offset in stops.indices where !stopped[offset] { stops[offset] = .infinity }
        }
        guard let peak = NP.nanArgmin(stops) else { return nil }
        return first + peak + 2
    }

    /// The landing found from the box bottom, moved back to where the board-side foot stopped falling
    /// when that is clearly earlier (detection.board_side_foot_landing).
    public static func boardSideFootLanding(
        _ track: PoseTrack, landing: Int, flight: Range<Int>, rule: SandLandingRule = SandLandingRule()
    ) -> Int {
        let footY = NP.medianFilterNearest(
            boardSideFootY(track, landing: landing), size: rule.decelerationSmoothing)
        let bodyHeight = NP.nanMedian(pySlice(track.boxHeights, flight.lowerBound, flight.upperBound))
        let maxFallLeft = rule.maxBoardSideFootFallLeftHeights * bodyHeight
        let ahead = Swift.max(1, PyRound.toInt(rule.fallLeftS * track.fps))
        var stopped = landing
        while stopped > Swift.max(flight.lowerBound, landing - ahead) {
            let before = stopped - 1
            let lowest = pySlice(footY, before, before + ahead + 1).max() ?? .nan
            guard lowest - footY[before] <= maxFallLeft else { break }
            stopped = before
        }
        return landing - stopped >= rule.minBoardSideFootFramesEarlier ? stopped : landing
    }

    /// Largest y (heel or toe centre) per frame of the foot that is nearer the board at the landing
    /// (detection._board_side_foot_y).
    static func boardSideFootY(_ track: PoseTrack, landing: Int) -> [Double] {
        let awayFromPit: Double = track.pitSide() == .left ? 1 : -1
        let feet = [Side.left, .right].map { side -> (nearness: Double, y: [Double]) in
            let heel = track.jointXY("\(side.rawValue)_heel")
            let heelX = NP.fillNaN(heel.map(\.x))
            let heelY = NP.fillNaN(heel.map(\.y))
            let toes = track.toeCenters(side)
            return (awayFromPit * (heelX[landing] + toes[landing].x), zip(heelY, toes).map { Swift.max($0, $1.y) })
        }
        return feet[0].nearness >= feet[1].nearness ? feet[0].y : feet[1].y
    }

    /// Reasons to check the landing by hand (detection.review_sand_landing).
    public static func reviewSandLanding(
        _ sandIndex: Int?, flight: Range<Int>, fps: Double, rule: SandLandingRule = SandLandingRule()
    ) -> [String] {
        guard let sandIndex else { return ["sand_landing_not_found"] }
        if Double(sandIndex - (flight.upperBound - 1)) > rule.maxAfterFlightS * fps {
            return ["sand_landing_late_after_flight"]
        }
        return []
    }
}
