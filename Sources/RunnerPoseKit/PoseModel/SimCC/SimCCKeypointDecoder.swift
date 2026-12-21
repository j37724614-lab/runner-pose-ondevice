import CoreML
import Foundation

/// SimCC models (RTMPose ...): per keypoint, one classification vector over x and one over y,
/// `splitRatio` times finer than the input crop.
///
/// Must match the pipeline's reference decoder (runner-analysis-pipeline
/// `core/pose_models/simcc.py`, after MMPose `get_simcc_maximum`):
///   - location = argmax / splitRatio, in crop pixels;
///   - score = the smaller of the two maxima;
///   - score <= 0 -> not found.
/// `SimCCDecoderTests` checks it against fixtures that script writes.
struct SimCCKeypointDecoder: KeypointDecoder {
    let splitRatio: Double
    /// Model input (crop) size: the space SimCC coordinates live in before the inverse affine.
    let inputWidth: Int
    let inputHeight: Int
    let keypointCount: Int

    init(spec: PoseModelSpec) throws {
        guard spec.output.kind == .simcc, let simcc = spec.output.simcc else {
            throw KeypointDecoderError.wrongOutputKind(expected: .simcc)
        }
        splitRatio = simcc.splitRatio
        inputWidth = spec.input.width
        inputHeight = spec.input.height
        keypointCount = spec.keypoints.count
    }

    func decode(_ output: PoseModelOutput, center: SIMD2<Double>, scale: SIMD2<Double>) throws -> [NativeKeypoint] {
        guard case .simcc(let x, let y) = output else {
            throw KeypointDecoderError.wrongOutputKind(expected: .simcc)
        }
        let rowsX = try Self.rows(x, name: "simcc_x")
        let rowsY = try Self.rows(y, name: "simcc_y")
        let xBins = Int((Double(inputWidth) * splitRatio).rounded())
        let yBins = Int((Double(inputHeight) * splitRatio).rounded())
        guard rowsX.count == keypointCount, rowsY.count == keypointCount,
              rowsX.first?.count == xBins, rowsY.first?.count == yBins else {
            throw KeypointDecoderError.shapeMismatch("expected \(keypointCount) keypoints with \(xBins)/\(yBins) SimCC bins")
        }
        let toFrame = Geometry.affineTransform(
            center: center,
            scale: scale,
            outputSize: SIMD2(Double(inputWidth), Double(inputHeight)),
            inverse: true
        )
        return Self.decodeCrop(rowsX: rowsX, rowsY: rowsY, splitRatio: splitRatio).map { point, score in
            // Match the server's missed-detection fallback before JSON export.
            guard score > 0 else { return NativeKeypoint(x: center.x, y: center.y, score: 0) }
            let frame = toFrame.apply(point)
            return NativeKeypoint(x: frame.x, y: frame.y, score: score)
        }
    }

    /// Crop-pixel locations and scores; `(-1, -1)` for keypoints with score <= 0.
    /// Pure arithmetic, so the parity test can feed it the reference fixtures directly.
    static func decodeCrop(
        rowsX: [[Double]], rowsY: [[Double]], splitRatio: Double
    ) -> [(SIMD2<Double>, Double)] {
        zip(rowsX, rowsY).map { vx, vy in
            let (ix, mx) = argmax(vx)
            let (iy, my) = argmax(vy)
            let score = min(mx, my)
            guard score > 0 else { return (SIMD2<Double>(-1, -1), score) }
            return (SIMD2<Double>(Double(ix) / splitRatio, Double(iy) / splitRatio), score)
        }
    }

    /// First index of the maximum, like numpy.argmax.
    static func argmax(_ values: [Double]) -> (Int, Double) {
        var best = 0
        var bestValue = -Double.infinity
        for (i, v) in values.enumerated() where v > bestValue {
            best = i
            bestValue = v
        }
        return (best, bestValue)
    }

    /// [1, K, N] or [K, N] MultiArray -> K rows of N values, read through the array's strides
    /// (Core ML may pad rows). Reads the backing memory directly: going through
    /// `array[[NSNumber]]` for RTMPose's 26 × (576 + 768) values took 14 ms a frame on iPad.
    static func rows(_ array: MLMultiArray, name: String) throws -> [[Double]] {
        let shape = array.shape.map(\.intValue)
        let strides = array.strides.map(\.intValue)
        let layout: (k: Int, n: Int, rowStride: Int, columnStride: Int)
        if shape.count == 3, shape[0] == 1 {
            layout = (shape[1], shape[2], strides[1], strides[2])
        } else if shape.count == 2 {
            layout = (shape[0], shape[1], strides[0], strides[1])
        } else {
            throw KeypointDecoderError.shapeMismatch("\(name) shape \(shape)")
        }
        let (k, n, rowStride, columnStride) = layout
        func read(_ value: (Int) -> Double) -> [[Double]] {
            (0..<k).map { row in (0..<n).map { column in value(row * rowStride + column * columnStride) } }
        }
        switch array.dataType {
        case .float32:
            return array.withUnsafeBufferPointer(ofType: Float.self) { values in read { Double(values[$0]) } }
        case .double:
            return array.withUnsafeBufferPointer(ofType: Double.self) { values in read { values[$0] } }
        #if arch(arm64)
        case .float16:
            return array.withUnsafeBufferPointer(ofType: Float16.self) { values in read { Double(values[$0]) } }
        #endif
        default:
            // Other element types: the slow subscript, by row and column.
            let batched = shape.count == 3
            return (0..<k).map { row in
                (0..<n).map { column in
                    let index: [NSNumber] = batched
                        ? [0, NSNumber(value: row), NSNumber(value: column)]
                        : [NSNumber(value: row), NSNumber(value: column)]
                    return array[index].doubleValue
                }
            }
        }
    }
}
