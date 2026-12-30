import Foundation

/// What Server does around YOLO26-seg (ultralytics' letterbox, box scaling and native-size masks, and
/// core/longjump/sand_mark.py), without any Apple framework.
///
/// On the landings of 26 stored jumps the outlines an iPad made with this and yolo26l-seg_384 overlap
/// those of the same model in PyTorch by 98 % (median, 2026-12-30).
enum OutlineMath {
    /// The pixels to look at around the runner's box: half a box more on every side, inside the frame.
    ///
    /// Server's own, larger model looks a whole box further. At this model's input size that left the
    /// feet too few pixels: against Server's sand marks on 15 stored jumps 1.5 cm off on average, 1.1 cm
    /// with half a box (2026-12-30).
    static func region(around box: BBox, width: Int, height: Int) -> [Int]? {
        let roi = [
            max(0, Int((box.x1 - box.width / 2).rounded(.down))),
            max(0, Int((box.y1 - box.height / 2).rounded(.down))),
            min(width, Int((box.x2 + box.width / 2).rounded(.up))),
            min(height, Int((box.y2 + box.height / 2).rounded(.up))),
        ]
        return roi[0] < roi[2] && roi[1] < roi[3] ? roi : nil
    }

    /// How a `width` x `height` picture sits in a `side` x `side` input: resized, centred, grey around it.
    struct Letterbox {
        var gain: Double
        var width: Int
        var height: Int
        var left: Int
        var top: Int

        init(width w: Int, height h: Int, side: Int) {
            gain = min(Double(side) / Double(h), Double(side) / Double(w))
            width = OutlineMath.round(Double(w) * gain)
            height = OutlineMath.round(Double(h) * gain)
            left = OutlineMath.round(Double(side - width) / 2 - 0.1)
            top = OutlineMath.round(Double(side - height) / 2 - 0.1)
        }
    }

    /// Draws the `roi` of a BGRA picture into a `side` x `side` BGRA input, resized as
    /// `cv2.resize(..., cv2.INTER_LINEAR)`.
    static func drawLetterbox(
        _ source: UnsafePointer<UInt8>, rowBytes sourceRowBytes: Int, roi: [Int],
        into target: UnsafeMutablePointer<UInt8>, rowBytes targetRowBytes: Int, side: Int
    ) -> Letterbox {
        let (left, top) = (roi[0], roi[1])
        let (width, height) = (roi[2] - left, roi[3] - top)
        let box = Letterbox(width: width, height: height, side: side)
        for y in 0..<side { memset(target + y * targetRowBytes, 114, side * 4) }
        let columns = taps(from: width, to: box.width), rows = taps(from: height, to: box.height)
        let xLow = columns.low.map { ($0 + left) * 4 }, xHigh = columns.high.map { ($0 + left) * 4 }
        // 11-bit weights, as cv2 uses
        let xWeight = columns.weight.map { Int32(($0 * 2048).rounded()) }
        var above = [Int32](repeating: 0, count: box.width * 4), below = above
        var widenedRow = -1

        func widen(_ row: Int, into line: inout [Int32]) {
            let pixels = source + (row + top) * sourceRowBytes
            line.withUnsafeMutableBufferPointer { out in
                xLow.withUnsafeBufferPointer { low in
                    xHigh.withUnsafeBufferPointer { high in
                        xWeight.withUnsafeBufferPointer { weight in
                            for x in 0..<box.width {
                                let a = pixels + low[x], b = pixels + high[x], w = weight[x]
                                for c in 0..<4 { out[x * 4 + c] = Int32(a[c]) * (2048 - w) + Int32(b[c]) * w }
                            }
                        }
                    }
                }
            }
        }
        for y in 0..<box.height {
            let row = rows.low[y]
            if row != widenedRow {
                if row == widenedRow + 1 && widenedRow >= 0 { swap(&above, &below) } else { widen(row, into: &above) }
                widen(rows.high[y], into: &below)
                widenedRow = row
            }
            let w = Int32((rows.weight[y] * 2048).rounded())
            let out = target + (y + box.top) * targetRowBytes + box.left * 4
            above.withUnsafeBufferPointer { a in
                below.withUnsafeBufferPointer { b in
                    for i in 0..<box.width * 4 {
                        // 8 + 11 + 11 bits just fit
                        out[i] = UInt8(truncatingIfNeeded: (a[i] * (2048 - w) + b[i] * w + (1 << 21)) >> 22)
                    }
                }
            }
        }
        return box
    }

    /// The runner among the detections (rows of x1 y1 x2 y2 score class, then the mask's coefficients):
    /// with Server's thresholds, then those of its second try for a seated runner. `runnerBox` and the
    /// box that is returned are in the ROI's pixels.
    static func runner(
        in rows: UnsafePointer<Float>, count: Int, rowStride: Int, letterbox: Letterbox,
        width: Int, height: Int, runnerBox: BBox
    ) -> (row: Int, box: BBox)? {
        var people: [(row: Int, box: BBox, score: Float, overlap: Double)] = []
        for i in 0..<count {
            let row = rows + i * rowStride
            guard row[4] > 0.1, row[5] == 0 else { continue }  // COCO class 0: person
            func inROI(_ value: Float, _ offset: Int, _ limit: Int) -> Double {
                min(max((Double(value) - Double(offset)) / letterbox.gain, 0), Double(limit))
            }
            let box = BBox(
                x1: inROI(row[0], letterbox.left, width), y1: inROI(row[1], letterbox.top, height),
                x2: inROI(row[2], letterbox.left, width), y2: inROI(row[3], letterbox.top, height)
            )
            people.append((i, box, row[4], box.iou(runnerBox)))
        }
        for (score, overlap) in [(Float(0.2), 0.1), (Float(0.1), 0.25)] {
            let sure = people.filter { $0.score > score }
            if let best = sure.max(by: { $0.overlap < $1.overlap }), best.overlap >= overlap {
                return (best.row, best.box)
            }
        }
        return nil
    }

    /// The runner's pixels in the ROI, row by row, from the model's 32 prototypes (`side` x `side` each,
    /// `planeStride` apart).
    static func mask(
        coefficients: UnsafePointer<Float>, prototypes: UnsafePointer<Float>, planeStride: Int, rowStride: Int,
        side: Int, width: Int, height: Int, box: BBox
    ) -> [Bool] {
        var map = [Float](repeating: 0, count: side * side)
        map.withUnsafeMutableBufferPointer { out in
            for k in 0..<32 {
                let factor = coefficients[k]
                for y in 0..<side {
                    let from = prototypes + k * planeStride + y * rowStride, to = out.baseAddress! + y * side
                    for x in 0..<side { to[x] += factor * from[x] }
                }
            }
        }
        let gain = min(Double(side) / Double(height), Double(side) / Double(width))
        let padX = (Double(side) - Double(width) * gain) / 2, padY = (Double(side) - Double(height) * gain) / 2
        let window = [round(padX - 0.1), round(padY - 0.1), side - round(padX + 0.1), side - round(padY + 0.1)]
        return enlarge(map, columns: side, window: window, width: width, height: height, box: box)
    }

    /// Enlarges the window (left, top, right, bottom) of a `columns`-wide map to `width` x `height` and
    /// keeps what is above 0 inside `box`.
    static func enlarge(
        _ map: UnsafePointer<Float>, columns: Int, window: [Int], width: Int, height: Int, box: BBox
    ) -> [Bool] {
        var mask = [Bool](repeating: false, count: width * height)
        let x = taps(from: window[2] - window[0], to: width), y = taps(from: window[3] - window[1], to: height)
        let x1 = max(0, Int(box.x1.rounded(.up))), x2 = min(width, Int(box.x2.rounded(.up)))
        let y1 = max(0, Int(box.y1.rounded(.up))), y2 = min(height, Int(box.y2.rounded(.up)))
        guard x1 < x2, y1 < y2 else { return mask }
        mask.withUnsafeMutableBufferPointer { out in
            x.low.withUnsafeBufferPointer { xLow in
                x.high.withUnsafeBufferPointer { xHigh in
                    x.weight.withUnsafeBufferPointer { xWeight in
                        for row in y1..<y2 {
                            let a = map + (window[1] + y.low[row]) * columns + window[0]
                            let b = map + (window[1] + y.high[row]) * columns + window[0]
                            let v = y.weight[row]
                            for column in x1..<x2 {
                                let l = xLow[column], h = xHigh[column], u = xWeight[column]
                                let upper = a[l] * (1 - u) + a[h] * u, lower = b[l] * (1 - u) + b[h] * u
                                out[row * width + column] = upper * (1 - v) + lower * v > 0
                            }
                        }
                    }
                }
            }
        }
        return mask
    }

    /// ``RunnerOutlines/Frame/runs`` of a mask.
    static func runs(_ mask: [Bool]) -> [Int] {
        var runs = [0], isRunner = false
        for pixel in mask {
            if pixel != isRunner {
                runs.append(0)
                isRunner = pixel
            }
            runs[runs.count - 1] += 1
        }
        return runs
    }

    /// Python's round.
    private static func round(_ value: Double) -> Int { Int(value.rounded(.toNearestOrEven)) }

    /// For every output pixel the two input pixels and the weight of the second (cv2 and torch agree on
    /// the positions: centres on centres, clamped at the edges).
    private static func taps(from input: Int, to output: Int) -> (low: [Int], high: [Int], weight: [Float]) {
        var low = [Int](repeating: 0, count: output), high = low
        var weight = [Float](repeating: 0, count: output)
        let scale = Double(input) / Double(output)
        for i in 0..<output {
            let position = min(max((Double(i) + 0.5) * scale - 0.5, 0), Double(input - 1))
            let first = Int(position)
            low[i] = first
            high[i] = min(first + 1, input - 1)
            weight[i] = Float(position - Double(first))
        }
        return (low, high, weight)
    }
}
