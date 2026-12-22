import Foundation

/// The image -> world homography Server computes from the clicked control points:
/// `cv2.findHomography(src, dst, cv2.RANSAC, 5.0)` on float32 points, applied with
/// `cv2.perspectiveTransform` (float32 in and out).
///
/// With Server's threshold of 5 (world metres) every control point is a RANSAC inlier, so
/// OpenCV's result is the homography with the least squared reprojection error in the world
/// (its final Levenberg-Marquardt refinement over the inliers). This starts from the algebraic
/// least-squares fit and runs the same refinement to convergence; on Server's sessions it agrees
/// with OpenCV to 1e-8 m, while the algebraic fit alone was up to 10 cm away.
struct ServerHomography: Equatable {
    /// Row-major 3x3, last entry 1.
    var matrix: [Double]

    init?(source: [AnalysisPoint], world: [AnalysisPoint]) {
        guard source.count == world.count, source.count >= 4 else { return nil }
        let src = source.map { (Double(Float($0.x)), Double(Float($0.y))) }
        let dst = world.map { (Double(Float($0.x)), Double(Float($0.y))) }
        guard var h = Self.leastSquares(src, dst) else { return nil }
        h = Self.refined(h, src, dst)
        matrix = h + [1]
    }

    init(matrix: [Double]) {
        self.matrix = matrix
    }

    /// `cv2.perspectiveTransform` on one float32 point.
    func transform(_ x: Double, _ y: Double) -> (x: Double, y: Double) {
        let px = Double(Float(x)), py = Double(Float(y))
        var w = px * matrix[6] + py * matrix[7] + matrix[8]
        guard abs(w) > Double(Float.ulpOfOne) else { return (0, 0) }
        w = 1 / w
        return (
            Double(Float((px * matrix[0] + py * matrix[1] + matrix[2]) * w)),
            Double(Float((px * matrix[3] + py * matrix[4] + matrix[5]) * w))
        )
    }

    /// `cv2.getPerspectiveTransform` for four float32 point pairs (exact).
    static func fourPoint(source: [(Double, Double)], destination: [(Double, Double)]) -> ServerHomography? {
        guard source.count == 4, destination.count == 4 else { return nil }
        let src = source.map { (Double(Float($0.0)), Double(Float($0.1))) }
        let dst = destination.map { (Double(Float($0.0)), Double(Float($0.1))) }
        guard let h = leastSquares(src, dst) else { return nil }
        return ServerHomography(matrix: h + [1])
    }

    // MARK: Fit

    private static func rows(_ src: [(Double, Double)], _ dst: [(Double, Double)]) -> ([[Double]], [Double]) {
        var rows: [[Double]] = []
        var targets: [Double] = []
        for ((x, y), (u, v)) in zip(src, dst) {
            rows.append([x, y, 1, 0, 0, 0, -u * x, -u * y]); targets.append(u)
            rows.append([0, 0, 0, x, y, 1, -v * x, -v * y]); targets.append(v)
        }
        return (rows, targets)
    }

    static func leastSquares(_ src: [(Double, Double)], _ dst: [(Double, Double)]) -> [Double]? {
        let (rows, targets) = rows(src, dst)
        var normal = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 8)
        var right = [Double](repeating: 0, count: 8)
        for (row, target) in zip(rows, targets) {
            for i in 0..<8 {
                right[i] += row[i] * target
                for j in 0..<8 { normal[i][j] += row[i] * row[j] }
            }
        }
        return solve(normal, right)
    }

    private static func residuals(_ h: [Double], _ src: [(Double, Double)], _ dst: [(Double, Double)]) -> [Double] {
        var out: [Double] = []
        for ((x, y), (u, v)) in zip(src, dst) {
            let w = h[6] * x + h[7] * y + 1
            out.append((h[0] * x + h[1] * y + h[2]) / w - u)
            out.append((h[3] * x + h[4] * y + h[5]) / w - v)
        }
        return out
    }

    /// Levenberg-Marquardt on the eight free entries, minimising the world reprojection error.
    private static func refined(_ start: [Double], _ src: [(Double, Double)], _ dst: [(Double, Double)]) -> [Double] {
        var h = start
        var lambda = 1e-3
        for _ in 0..<100 {
            var jacobian: [[Double]] = []
            for (x, y) in src {
                let w = h[6] * x + h[7] * y + 1
                let xi = (h[0] * x + h[1] * y + h[2]) / w
                let yi = (h[3] * x + h[4] * y + h[5]) / w
                jacobian.append([x / w, y / w, 1 / w, 0, 0, 0, -x * xi / w, -y * xi / w])
                jacobian.append([0, 0, 0, x / w, y / w, 1 / w, -x * yi / w, -y * yi / w])
            }
            let r = residuals(h, src, dst)
            let cost = r.reduce(0) { $0 + $1 * $1 }
            var a = [[Double]](repeating: [Double](repeating: 0, count: 8), count: 8)
            var g = [Double](repeating: 0, count: 8)
            for (row, value) in zip(jacobian, r) {
                for i in 0..<8 {
                    g[i] += row[i] * value
                    for j in 0..<8 { a[i][j] += row[i] * row[j] }
                }
            }
            var step: [Double]?
            while true {
                var damped = a
                for i in 0..<8 { damped[i][i] += lambda * a[i][i] }
                if let candidate = solve(damped, g) {
                    let trial = zip(h, candidate).map { $0 - $1 }
                    let trialCost = residuals(trial, src, dst).reduce(0) { $0 + $1 * $1 }
                    if trialCost < cost {
                        h = trial
                        lambda = max(lambda / 10, 1e-12)
                        step = candidate
                        break
                    }
                }
                lambda *= 10
                if lambda > 1e12 { return h }
            }
            let largest = h.map(abs).max() ?? 0
            if let step, (step.map(abs).max() ?? 0) <= 1e-15 * (largest + 1e-15) { break }
        }
        return h
    }

    private static func solve(_ matrix: [[Double]], _ target: [Double]) -> [Double]? {
        let count = target.count
        var rows = matrix.enumerated().map { $0.element + [target[$0.offset]] }
        for column in 0..<count {
            guard let pivot = (column..<count).max(by: { abs(rows[$0][column]) < abs(rows[$1][column]) }),
                  abs(rows[pivot][column]) > 1e-300 else { return nil }
            rows.swapAt(column, pivot)
            let scale = rows[column][column]
            for k in column...count { rows[column][k] /= scale }
            for row in 0..<count where row != column {
                let factor = rows[row][column]
                guard factor != 0 else { continue }
                for k in column...count { rows[row][k] -= factor * rows[column][k] }
            }
        }
        return rows.map { $0[count] }
    }
}
