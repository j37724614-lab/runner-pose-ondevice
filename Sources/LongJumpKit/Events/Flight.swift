extension JumpEventDetection {

    /// [start, end) of the longest airborne run; failing that, of the longest lifted run
    /// (detection.find_flight).
    public static func findFlight(_ track: PoseTrack, rule: FlightRule = FlightRule()) -> Range<Int>? {
        let bottomY = track.bottomY
        let heights = track.boxHeights
        let minLength = Swift.max(1, PyRound.toInt(rule.minFlightS * track.fps))
        let groundY = groundYPerFrame(track, rule: rule)
        var airborne = [Bool](repeating: false, count: bottomY.count)
        for index in bottomY.indices {
            if let ground = groundY[index] {
                airborne[index] = bottomY[index] < ground - rule.riseRatio * heights[index]
            }
        }
        if let flight = Runs.longestTrueRun(airborne, minLength: minLength) { return flight }
        var best: Range<Int>?
        for run in liftedFlightRuns(track, rule: rule)
        where run.count >= minLength && (best == nil || run.count > best!.count) {
            best = run
        }
        return best
    }

    /// Per frame: (local ground y2 - y2) / bbox height, NaN where there is no ground
    /// (detection.bottom_rise).
    public static func bottomRise(_ track: PoseTrack, rule: FlightRule = FlightRule()) -> [Double] {
        let bottomY = track.bottomY
        let heights = track.boxHeights
        return groundYPerFrame(track, rule: rule).enumerated().map { index, ground in
            ground.map { ($0 - bottomY[index]) / heights[index] } ?? .nan
        }
    }

    /// Every run from the feet leaving the ground to landing: above lift_ratio, with min_rise_s in
    /// a row above rise_ratio (detection.lifted_flight_runs).
    public static func liftedFlightRuns(_ track: PoseTrack, rule: FlightRule = FlightRule()) -> [Range<Int>] {
        let rise = bottomRise(track, rule: rule)
        let minRise = Swift.max(1, PyRound.toInt(rule.minRiseS * track.fps))
        return Runs.trueRuns(rise.map { $0 > rule.liftRatio }).filter { run in
            Runs.longestTrueRun(rise[run].map { $0 > rule.riseRatio }, minLength: minRise) != nil
        }
    }

    /// The ground's box bottom y2 is at most this x bbox height larger than the lowest foot point: the box
    /// can also hold something in front of the feet, such as a cone.  The foot points lie inside the shoe,
    /// so the box bottom usually is about 0.015 larger.
    static let maxBoxBelowFootHeights = 0.03
    static let footJointsOnGround = ["big_toe", "small_toe", "heel"]
    static let minFootScore = 0.3

    /// Ground y2 of every frame, nil where neither side has frames (detection._ground_y_per_frame).
    static func groundYPerFrame(_ track: PoseTrack, rule: FlightRule) -> [Double?] {
        let bottomY = bottomYNearFeet(track)
        let reach = Swift.max(1, PyRound.toInt(rule.groundReachS * track.fps))
        return bottomY.indices.map { Runs.localGroundY(bottomY, index: $0, reach: reach) }
    }

    /// Box bottom y2 of every frame, limited by the feet (detection._bottom_y_near_feet); the box bottom
    /// itself where no foot is seen.  Only for the ground: a foot outside the picture gets a wrong point,
    /// which would pull a frame's own bottom up to the knees.
    static func bottomYNearFeet(_ track: PoseTrack) -> [Double] {
        let feet = Side.allCases.flatMap { side in
            footJointsOnGround.compactMap { track.jointIndex["\(side.rawValue)_\($0)"] }
        }
        let heights = track.boxHeights
        return track.bottomY.enumerated().map { index, bottom in
            let seen = feet.filter { track.jointScores[index][$0] >= minFootScore }
            let limit = NP.nanMax(seen.map { track.jointsXY[index][$0].y }) + maxBoxBelowFootHeights * heights[index]
            return NP.nanMin([bottom, limit])
        }
    }

    /// Index of the highest point (smallest y2) inside the flight [start, end)
    /// (detection.flight_apex).  The Python raises when the slice has no finite value; the flight
    /// start is returned then.
    public static func flightApex(bottomY: [Double], flight: Range<Int>) -> Int {
        apexIndex(bottomY, flight) ?? flight.lowerBound
    }

    static func apexIndex(_ bottomY: [Double], _ flight: Range<Int>) -> Int? {
        NP.nanArgmin(pySlice(bottomY, flight.lowerBound, flight.upperBound)).map { flight.lowerBound + $0 }
    }
}
