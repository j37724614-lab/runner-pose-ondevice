/// Thresholds of the long-jump analysis: the Python rule dataclasses with the same defaults.
/// Change them only together with the server (they were tuned on the 27-jump GT).

/// detection.FlightRule: airborne = local ground y2 - y2 > rise_ratio x bbox height, for at
/// least min_flight_s.  When no run passes, a run above lift_ratio whose part above rise_ratio
/// lasts min_rise_s counts too, from the feet leaving the ground to landing (a short, flat jump:
/// 12-23 14:13 and 14:15).
public struct FlightRule: Sendable, Equatable {
    public var minFlightS = 0.3
    public var riseRatio = 0.15
    public var liftRatio = 0.03
    public var minRiseS = 0.1
    public var groundReachS = 1.5
    public init() {}
}

/// detection.SandLandingRule: landing = the frame after the largest drop in downward y2 velocity, where
/// the feet have (nearly) stopped falling; moved back to where the board-side foot stopped when that is
/// clearly earlier (the feet can land one after the other).
public struct SandLandingRule: Sendable, Equatable {
    public var smoothing = 5
    public var decelerationSmoothing = 3
    public var descentSearchAfterFlight = 10
    public var searchBeforeFlightEnd = 2
    public var stillSpeedHeightsPerS = 0.2
    public var stillFrames = 3
    public var maxAfterFlightS = 0.25
    public var maxFallLeftHeights = 0.08
    public var fallLeftS = 0.1
    public var maxBoardSideFootFallLeftHeights = 0.03
    public var minBoardSideFootFramesEarlier = 2
    public init() {}
}

/// detection.BoardContactRule: take-off timing from the normalised toe-centre speed.
public struct BoardContactRule: Sendable, Equatable {
    public var maxStillSpeedPerS = 3.55
    public var toeOffMaxStillSpeedPerS = 1.15
    public var maxBridgeFrames = 1
    public var speedSmoothing = 3
    public var boardDistanceRatio = 0.03
    public var maxGapBeforeFlight = 6
    public var maxFramesBack = 25
    public var adaptiveTdRatio = 0.75
    public var adaptiveTdMaxDisagreementFrames = 2
    public var adaptiveValleyLookbackFrames = 14
    public var adaptiveReferenceLookbackFrames = 12
    public var adaptiveReferencePercentile = 80.0
    public var adaptiveFloorSamples = 3
    public var fixedTdMinReferenceRatio = 1.10
    public var fixedTdMaxPrecontactBelowFraction = 0.50
    public init() {}
}

/// detection.TrimRule: cut the clip when the athlete starts getting up after sitting in the sand.
public struct TrimRule: Sendable, Equatable {
    public var coarsePercentile = 95.0
    public var fastRatio = 0.5
    public var slowRatio = 0.35
    public var slowHold = 10
    public var settleWindow = 60
    public var riseRatio = 1.2
    public var riseHold = 5
    public var speedSmoothing = 9
    public var heightSmoothing = 5
    public init() {}
}

/// detection.BoardRule: white blob (low S, high V) whose surrounding ring is mostly red runway.
public struct BoardRule: Sendable, Equatable {
    public var ringPx = 6
    public var minArea = 150
    public var maxArea = 5000
    public var minRingRed = 0.5
    /// In the colour-corrected picture the board is only looked for between the pit's long sides,
    /// extended and widened by this x the pit's width (as in the App).
    public var searchMargin = 0.15
    public init() {}
}

/// sand_mark.SandMarkRule, the part that is read once the runner's outlines are there (how they are
/// found is RunnerPoseKit's RunnerSegmenter).  Heights are bbox heights.
public struct SandMarkRule: Sendable, Equatable {
    /// Joints below this score are not used.
    public var minJointScore = 0.3
    /// A column touches the sand only with this much of the body in it, or with a foot or hand joint
    /// within `footHandRadiusRatio`: thin slivers of sand or shadow glued to the outline do not.
    public var minColumnThicknessRatio = 0.25
    public var footHandRadiusRatio = 0.15
    /// A contact counts when the outline still touches the sand within `contactPersistTolerance`
    /// (|dx| + |dy| / 2) in every frame of the next `contactPersistS`.
    public var contactPersistS = 0.05
    public var contactPersistTolerance = 0.02
    /// A foot this near the sand in the landing frame counts at once: the first touch leaves a mark.
    public var landingFootOnSand = 0.02
    /// How far a foot contact may slide down its outline onto the sand, and how level the sand is.
    public var footSettleRadius = 0.06
    public var footSettleLevel = 0.02
    public init() {}
}
