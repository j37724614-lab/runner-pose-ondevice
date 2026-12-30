import Foundation

/// The mark in the sand nearest the board (temporal_contact.py, with outlines instead of pictures): the
/// body parts that touch the sand and stay put, plus the feet on the sand in the landing frame.  A foot is
/// then slid down its outline onto the sand.  Whether the sand itself visibly changed is not looked at:
/// that needs the pictures, and does not move the mark.
public enum SandMarkFinder {
    /// temporal_contact.Contact.
    struct Contact: Equatable {
        var frame: Int
        var point: SIMD2<Int>
        var part: String
        var joint: String
        var intoPit: Double
    }

    /// The lowest pixel (largest y) of every column with a runner in it, in source-frame pixels, and how
    /// many pixels of the column are the runner's (temporal_contact._outline).
    struct Outline {
        var points: [SIMD2<Int>] = []
        var thickness: [Int] = []

        init(_ runner: RunnerMask) {
            let mask = runner.mask
            for x in 0..<mask.width {
                var lowest = -1, count = 0
                for y in 0..<mask.height where mask.data[y * mask.width + x] != 0 {
                    lowest = y
                    count += 1
                }
                if count > 0 {
                    points.append(SIMD2(x + runner.left, lowest + runner.top))
                    thickness.append(count)
                }
            }
        }
    }

    /// The landing being searched (temporal_contact._SandLanding).
    struct Landing {
        var track: PoseTrack
        var first: Int
        var last: Int
        /// The sand's y: the box bottom y2 in the landing frame.
        var floor: Double
        /// The runner's box height in the landing frame.
        var height: Double
        var homography: PitHomography
        var axis: RunAxis
        var rule: SandMarkRule
    }

    /// sand_mark.find_sand_mark: the nearest-to-board mark from the sand landing to the end of `track`
    /// (already trimmed), or nil.
    public static func findSandMark(
        track: PoseTrack, sandLandingFrame: Int, runSide: Side, homography: PitHomography,
        masks: RunnerMaskSource, rule: SandMarkRule = SandMarkRule()
    ) -> SandMark? {
        let indexByFrame = track.indexByFrame()
        guard let landIndex = indexByFrame[sandLandingFrame], let last = track.frames.last else { return nil }
        let landing = Landing(
            track: track, first: sandLandingFrame, last: last, floor: sandSurfaceY(track, landIndex),
            height: landingHeight(track, landIndex), homography: homography,
            axis: homography.runAxis(toward: runSide), rule: rule)
        var contacts: [Contact] = []
        var touching: [Int: [SIMD2<Int>]] = [:]
        var outlines: [Int: Outline] = [:]
        var searched = 0
        for frame in sandLandingFrame...last {
            guard let index = indexByFrame[frame], isFinite(track.boxes[index]) else { continue }
            searched += 1
            guard let mask = masks.runnerMask(frame: frame) else { continue }
            let outline = Outline(mask)
            outlines[frame] = outline
            touching[frame] = touchingPoints(outline, index, landing)
            contacts += frameContacts(outline, index, landing)
        }
        guard let contact = nearestContact(contacts, touching: touching, outlines: outlines, landing) else { return nil }
        return SandMark(
            frame: contact.frame, imagePx: contact.point, joint: contact.joint, bodyPart: contact.part,
            framesSearched: searched)
    }

    /// sand_mark.sand_surface_y: the box bottom y2 at the landing frame, else the largest heel/toe y.
    static func sandSurfaceY(_ track: PoseTrack, _ index: Int) -> Double {
        let bottom = track.boxes[index][3]
        if bottom.isFinite { return bottom }
        return NP.nanMax(Side.allCases.flatMap { side in
            ["big_toe", "small_toe", "heel"].map {
                DistanceMeasurement.jointPoint(track, "\(side.rawValue)_\($0)", index).y
            }
        })
    }

    /// temporal_contact.landing_height: the box height at the landing (the median one without a box).
    static func landingHeight(_ track: PoseTrack, _ index: Int) -> Double {
        let height = track.boxes[index][3] - track.boxes[index][1]
        if height.isFinite, height > 0 { return height }
        let heights = track.boxes.filter(isFinite).map { $0[3] - $0[1] }
        return heights.isEmpty ? 0 : NP.median(heights)
    }

    // MARK: one frame

    /// The outline's points a contact can have: a little above the sand of the first touch to well below
    /// it, as the final contact can be displaced in depth or sink in.
    private static func isInBand(_ point: SIMD2<Int>, _ landing: Landing, height: Double) -> Bool {
        let y = Double(point.y)
        return y >= landing.floor - 0.10 * height && y <= landing.floor + 0.23 * height
    }

    /// temporal_contact._touching_points: outline points near the sand with body above them, a thick
    /// column or a confident foot/hand joint nearby.  They confirm that the runner still rests there.
    static func touchingPoints(_ outline: Outline, _ index: Int, _ landing: Landing) -> [SIMD2<Int>] {
        let track = landing.track, rule = landing.rule, height = landing.height
        guard boxHeight(track, index) > 0 else { return [] }
        let radius = rule.footHandRadiusRatio * height
        let anchors = track.jointIndex.compactMap { name, column -> SIMD2<Double>? in
            guard ["heel", "big_toe", "small_toe", "ankle", "wrist"].contains(where: name.hasSuffix) else { return nil }
            return confidentJoint(track, index, name, rule)
        }
        return zip(outline.points, outline.thickness).filter { point, thickness in
            guard isInBand(point, landing, height: height) else { return false }
            if Double(thickness) >= height * rule.minColumnThicknessRatio { return true }
            let point = SIMD2<Double>(point)
            return anchors.contains { length(point - $0) <= radius }
        }.map(\.0)
    }

    /// temporal_contact._frame_contacts: the outline points on the sand, inside the marked pit, that
    /// belong to a body part.
    static func frameContacts(_ outline: Outline, _ index: Int, _ landing: Landing) -> [Contact] {
        let track = landing.track, rule = landing.rule
        let height = boxHeight(track, index)
        guard height > 0 else { return [] }
        let homography = landing.homography
        let pitLength = homography.xRange.1 - homography.xRange.0
        let pitY = homography.calibration.worldPoints.map(\.y)
        let parts = bodyParts(track, index, height: height, rule)
        var found = [[Contact]](repeating: [], count: parts.count)
        for (point, thickness) in zip(outline.points, outline.thickness)
        where isInBand(point, landing, height: height) {
            // the nearest part, the first of equally near ones
            var nearest: (slot: Int, distance: Double)?
            for (slot, part) in parts.enumerated() {
                let distance = part.distance(SIMD2<Double>(point))
                if nearest == nil || distance < nearest!.distance { nearest = (slot, distance) }
            }
            guard let nearest, nearest.distance <= 1 else { continue }
            let part = parts[nearest.slot]
            let isLimb = part.name == "foot" || part.name == "hand"
            guard isLimb || Double(thickness) >= height * rule.minColumnThicknessRatio else { continue }
            let world = homography.toWorld(SIMD2<Double>(point))
            let intoPit = landing.axis.intoPit(world.x)
            guard world.x.isFinite, world.y.isFinite, intoPit >= 0, intoPit <= pitLength,
                  world.y >= pitY.min()!, world.y <= pitY.max()!
            else { continue }
            found[nearest.slot].append(Contact(
                frame: track.frames[index], point: point, part: part.name, joint: part.joint, intoPit: intoPit))
        }
        return found.flatMap { $0 }
    }

    /// A body part and how far a point is from its surface; 1 is the farthest that still belongs to it.
    private struct BodyPart {
        var name: String
        var joint: String
        var distance: (SIMD2<Double>) -> Double
    }

    /// temporal_contact._body_distances.
    private static func bodyParts(
        _ track: PoseTrack, _ index: Int, height: Double, _ rule: SandMarkRule
    ) -> [BodyPart] {
        var parts: [BodyPart] = []
        var hips: [SIMD2<Double>] = []
        for side in Side.allCases.map(\.rawValue) {
            func joint(_ name: String) -> SIMD2<Double>? { confidentJoint(track, index, "\(side)_\(name)", rule) }
            if let heel = joint("heel"), let toe = joint("big_toe") ?? joint("small_toe") {
                let limit = max(heel.y, toe.y) + 0.065 * height
                parts.append(BodyPart(name: "foot", joint: "\(side)_heel") {
                    $0.y > limit ? .infinity : segmentDistance($0, heel, toe) / (0.105 * height)
                })
            }
            if let hip = joint("hip") { hips.append(hip) }
            if let wrist = joint("wrist"), let elbow = joint("elbow") {
                let palm = wrist + 0.25 * (wrist - elbow)
                parts.append(BodyPart(name: "hand", joint: "\(side)_wrist") {
                    segmentDistance($0, wrist, palm) / (0.095 * height)
                })
            }
            for name in ["knee", "elbow", "shoulder"] {
                guard let anchor = joint(name) else { continue }
                let surface = anchor + SIMD2(0, 0.025 * height)
                parts.append(BodyPart(name: name, joint: "\(side)_\(name)") {
                    length($0 - surface) / (0.075 * height)
                })
            }
        }
        if let first = hips.first, let last = hips.last {
            // The hips are inside the body; the seat that touches the sand is below them.
            let (a, b) = last.x < first.x ? (last, first) : (first, last)
            let limit = max(a.y, b.y) + 0.17 * height
            let below = SIMD2(0, 0.12 * height)
            parts.append(BodyPart(name: "buttocks", joint: "pelvis") {
                $0.y > limit ? .infinity : segmentDistance($0, a + below, b + below) / (0.125 * height)
            })
        }
        return parts
    }

    // MARK: over the frames

    /// temporal_contact._nearest_contact: the contact nearest the board among those that count, slid down
    /// onto the sand.
    static func nearestContact(
        _ contacts: [Contact], touching: [Int: [SIMD2<Int>]], outlines: [Int: Outline], _ landing: Landing
    ) -> Contact? {
        // a foot on the sand in the landing frame leaves a mark even when it then slides on
        let lowest = landing.floor - landing.rule.landingFootOnSand * landing.height
        var nearest: Contact?
        // the persistent ones first, as on Server: of equally near ones the first counts
        let persistent = contacts.map { isPersistent($0, touching: touching, landing) }
        let firstTouch = contacts.map {
            $0.part == "foot" && $0.frame == landing.first && Double($0.point.y) >= lowest
        }
        let kept = contacts.indices.filter { persistent[$0] } + contacts.indices.filter { firstTouch[$0] && !persistent[$0] }
        for contact in kept.map({ contacts[$0] })
        where nearest == nil || (contact.intoPit, contact.frame) < (nearest!.intoPit, nearest!.frame) {
            nearest = contact
        }
        return nearest.map { settleFootOnSand($0, outlines[$0.frame], landing) }
    }

    /// temporal_contact.persistent_contacts for one contact: the outline still touches the sand near it in
    /// every one of the next frames.  A limb that is still falling or flying past moves on.  A frame
    /// without any contact says nothing; one past the end leaves the contact unconfirmed.
    static func isPersistent(_ contact: Contact, touching: [Int: [SIMD2<Int>]], _ landing: Landing) -> Bool {
        let tolerance = landing.rule.contactPersistTolerance * landing.height
        let steps = max(1, PyRound.toInt(landing.rule.contactPersistS * landing.track.fps))
        for frame in (contact.frame + 1)...(contact.frame + steps) {
            guard let points = touching[frame], !points.isEmpty else {
                if frame > landing.last { return false }
                continue
            }
            let isNear = points.contains {
                Double(abs($0.x - contact.point.x)) + 0.5 * Double(abs($0.y - contact.point.y)) <= tolerance
            }
            if !isNear { return false }
        }
        return true
    }

    /// temporal_contact.settle_foot_on_sand: a foot driven into the sand at a slant shows only the shin,
    /// whose edge nearest the board is a few px above the sand.  Of the outline points around the contact
    /// that are no nearer the board, those level with the lowest one are the sand; the one nearest the
    /// board is taken.
    static func settleFootOnSand(_ contact: Contact, _ outline: Outline?, _ landing: Landing) -> Contact {
        guard contact.part == "foot", let outline else { return contact }
        let rule = landing.rule, height = landing.height
        let around = outline.points.compactMap { point -> (point: SIMD2<Int>, intoPit: Double)? in
            let away = SIMD2<Double>(point) - SIMD2<Double>(contact.point)
            guard length(away) <= rule.footSettleRadius * height else { return nil }
            let intoPit = landing.axis.intoPit(landing.homography.toWorld(SIMD2<Double>(point)).x)
            return intoPit.isFinite && intoPit >= contact.intoPit ? (point, intoPit) : nil
        }
        guard let lowest = around.map(\.point.y).max() else { return contact }
        let level = Double(lowest) - rule.footSettleLevel * height
        var settled = contact
        var nearest = Double.infinity
        for (point, intoPit) in around where Double(point.y) >= level && intoPit < nearest {
            nearest = intoPit
            settled.point = point
            settled.intoPit = intoPit
        }
        return settled
    }

    // MARK: geometry

    /// temporal_contact._joint: the joint's image point when it is there and trusted.
    private static func confidentJoint(
        _ track: PoseTrack, _ index: Int, _ name: String, _ rule: SandMarkRule
    ) -> SIMD2<Double>? {
        let point = DistanceMeasurement.jointPoint(track, name, index)
        guard point.x.isFinite, point.y.isFinite, !(track.jointScore(name, at: index) < rule.minJointScore) else {
            return nil
        }
        return point
    }

    private static func segmentDistance(_ point: SIMD2<Double>, _ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Double {
        let axis = b - a, away = point - a
        let along = (away.x * axis.x + away.y * axis.y) / max(1, axis.x * axis.x + axis.y * axis.y)
        return length(away - min(max(along, 0), 1) * axis)
    }

    private static func length(_ v: SIMD2<Double>) -> Double { (v.x * v.x + v.y * v.y).squareRoot() }

    private static func boxHeight(_ track: PoseTrack, _ index: Int) -> Double {
        track.boxes[index][3] - track.boxes[index][1]
    }

    private static func isFinite(_ box: SIMD4<Double>) -> Bool { (0..<4).allSatisfy { box[$0].isFinite } }
}
