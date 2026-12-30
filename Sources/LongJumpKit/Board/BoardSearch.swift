import Foundation

/// A board whose colours are off (detection.gray_world .. in_board_search): at dusk the shade is lit by
/// the blue sky, so the white board turns bluish and the red runway purplish.
extension BoardDetector {
    /// detection.gray_world: every colour scaled so that the picture's mean blue, green and red are equal.
    static func grayWorld(_ image: PixelImage) -> PixelImage {
        var sums = [0, 0, 0]
        for y in 0..<image.height {
            for x in 0..<image.width {
                let p = image.bgr(x: x, y: y)
                sums[0] += Int(p.b)
                sums[1] += Int(p.g)
                sums[2] += Int(p.r)
            }
        }
        let means = sums.map { Double($0) / Double(image.width * image.height) }
        let grey = NP.mean(means)
        let tables = means.map { mean in
            (0..<256).map { UInt8(min(max(Double($0) * (grey / max(mean, 1e-6)), 0), 255)) }
        }
        var data = [UInt8]()
        data.reserveCapacity(image.width * image.height * 3)
        for y in 0..<image.height {
            for x in 0..<image.width {
                let p = image.bgr(x: x, y: y)
                data.append(tables[0][Int(p.b)])
                data.append(tables[1][Int(p.g)])
                data.append(tables[2][Int(p.r)])
            }
        }
        return PixelImage(width: image.width, height: image.height, layout: .bgr, data: data)
    }

    /// detection.detect_board_color_corrected: when the picture itself shows no board, look in the
    /// corrected one, only where the pit's anchors say a board can be (the pit's white tarpaulin would
    /// pass for one).
    static func detectBoardColorCorrected(
        _ image: PixelImage, pitAnchors: [SIMD2<Double>], pitSide: Side
    ) -> BinaryMask? {
        let rule = BoardRule()
        let size = SIMD2(Double(image.width), Double(image.height))
        let anchors = pitAnchors.map { $0 / size }
        let (components, candidates) = boardCandidates(grayWorld(image), rule: rule)
        var best: BoardCandidate?
        for candidate in candidates where candidate.ringRed >= rule.minRingRed {
            let (x, y, width, height) = (candidate.bbox[0], candidate.bbox[1], candidate.bbox[2], candidate.bbox[3])
            // as the App does: the outer edge (one pixel more) on the right and below
            let corner = SIMD2(Double(x), Double(y)) / size
            let opposite = SIMD2(Double(x + width), Double(y + height)) / size
            guard isInBoardSearch(pitAnchors: anchors, corner: corner, opposite: opposite, pitSide: pitSide) else {
                continue
            }
            if best == nil || (candidate.ringRed, candidate.area) > (best!.ringRed, best!.area) { best = candidate }
        }
        return best.map { components.mask(of: $0.label) }
    }

    /// detection.in_board_search, the App's TakeoffBoardSearch rule: the whole box is beyond the pit's end
    /// on the run-up side, at most a pit's length away, between the pit's long sides extended and widened
    /// by `searchMargin` x the pit's width.  Everything in fractions of the frame; the six anchors are
    /// top left, top right, bottom right, bottom left, top middle, bottom middle.
    static func isInBoardSearch(
        pitAnchors: [SIMD2<Double>], corner: SIMD2<Double>, opposite: SIMD2<Double>, pitSide: Side
    ) -> Bool {
        guard pitAnchors.count == 6 else { return false }
        let (tl, tr, br, bl, tm, bm) =
            (pitAnchors[0], pitAnchors[1], pitAnchors[2], pitAnchors[3], pitAnchors[4], pitAnchors[5])
        let corners = [corner, SIMD2(opposite.x, corner.y), SIMD2(corner.x, opposite.y), opposite]
        let pitLeft = (tl + bl) / 2, pitRight = (tr + br) / 2
        let pitWidth = length(bm - tm), pitLength = length(pitRight - pitLeft)
        if pitWidth == 0 || pitLength == 0 { return false }
        let isBeyond = pitSide == .left
            ? areBeyond(corners, tr, br, interior: pitLeft) : areBeyond(corners, tl, bl, interior: pitRight)
        guard isBeyond else { return false }
        let near = pitSide == .left ? pitRight : pitLeft
        if length((corner + opposite) / 2 - near) > pitLength { return false }
        let margin = pitWidth * BoardRule().searchMargin
        let topLine = tr - tl, bottomLine = br - bl
        if length(topLine) == 0 || length(bottomLine) == 0 { return false }
        return corners.allSatisfy {
            signedDistance(topLine, $0 - tm) >= -margin && signedDistance(bottomLine, $0 - bm) <= margin
        }
    }

    /// detection._beyond: all points on the side of the line a-b away from `interior`.
    private static func areBeyond(
        _ points: [SIMD2<Double>], _ a: SIMD2<Double>, _ b: SIMD2<Double>, interior: SIMD2<Double>
    ) -> Bool {
        let direction = b - a
        if length(direction) == 0 { return false }
        let inside = signedDistance(direction, interior - a)
        return points.allSatisfy { signedDistance(direction, $0 - a) * inside < 0 }
    }

    private static func signedDistance(_ direction: SIMD2<Double>, _ delta: SIMD2<Double>) -> Double {
        (direction.x * delta.y - direction.y * delta.x) / length(direction)
    }

    private static func length(_ v: SIMD2<Double>) -> Double { hypot(v.x, v.y) }

    // MARK: the operator's line

    /// takeoff_board.confirmed_board: the operator's line in the frame's pixels, with the mask of the
    /// board it was taken from when there is one.  nil when the selection cannot be used.
    public static func confirmedBoard(
        _ image: PixelImage, _ selection: ConfirmedTakeoffLine?, pitSide: Side
    ) -> BoardView? {
        guard let selection, ["manual", "candidate"].contains(selection.source), selection.points.count == 2,
              selection.points.allSatisfy({ (0...1).contains($0.x) && (0...1).contains($0.y) })
        else { return nil }
        let size = SIMD2(Double(image.width), Double(image.height))
        let a = selection.points[0] * size, b = selection.points[1] * size
        let line = b.y < a.y ? TakeoffLine(top: b, bottom: a) : TakeoffLine(top: a, bottom: b)
        if line.bottom.y - line.top.y < 1 { return nil }
        let mask = selection.source == "candidate" ? detectBoard(image, confirmedLine: line, pitSide: pitSide).mask : nil
        return BoardView(mask: mask, line: line, lineSource: "confirmed_\(selection.source)")
    }
}
