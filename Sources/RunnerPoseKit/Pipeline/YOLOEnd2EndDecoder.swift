import Foundation

/// YOLO26's end-to-end output, `[1, N, 6]` rows of x1, y1, x2, y2, confidence, class in the
/// model's letterboxed input pixels, turned into boxes in source-image pixels.
///
/// The arithmetic is the UltralyticsYOLO package's (v8.9.25: `ObjectDetector.processEnd2EndResults`,
/// `BasePredictor.letterboxTransform` / `inputRect`), which follows Ultralytics' Python LetterBox:
/// gain = min(model / source), padding = round((model - round(source * gain)) / 2 - 0.1). The
/// detector used to go through that package, which also drew every frame into an annotated
/// `UIImage` nobody read; decoding here gives the same boxes without the drawing.
struct YOLOEnd2EndDecoder: Sendable {
    struct Box: Equatable, Sendable {
        var classIndex: Int
        var confidence: Float
        var x1: Double
        var y1: Double
        var x2: Double
        var y2: Double
    }

    /// The model's input size in pixels (640 × 640 for the bundled YOLO26 models).
    var modelWidth: Int
    var modelHeight: Int
    /// Rows at or below this confidence are skipped, as in the package (`conf > threshold`).
    var confidenceThreshold: Float
    /// The package's `numItemsThreshold`: at most this many boxes, of any class.
    var maxBoxes: Int = 30

    /// `value(row, field)` reads one number of the `[1, rows, fields]` output.
    func decode(
        rows: Int,
        fields: Int,
        imageWidth: Double,
        imageHeight: Double,
        value: (_ row: Int, _ field: Int) -> Float
    ) -> [Box] {
        guard fields >= 5, let letterbox = letterbox(imageWidth: imageWidth, imageHeight: imageHeight) else {
            return []
        }
        var boxes: [Box] = []
        for row in 0..<rows {
            let confidence = value(row, 4)
            guard confidence > confidenceThreshold else { continue }
            let x1 = (Double(value(row, 0)) - letterbox.padX) / letterbox.gain
            let y1 = (Double(value(row, 1)) - letterbox.padY) / letterbox.gain
            let x2 = (Double(value(row, 2)) - letterbox.padX) / letterbox.gain
            let y2 = (Double(value(row, 3)) - letterbox.padY) / letterbox.gain
            func clamp(_ v: Double, _ limit: Double) -> Double { min(max(v, 0), limit) }
            boxes.append(Box(
                classIndex: fields > 5 ? Int(value(row, 5)) : 0,
                confidence: confidence,
                x1: clamp(min(x1, x2), imageWidth),
                y1: clamp(min(y1, y2), imageHeight),
                x2: clamp(max(x1, x2), imageWidth),
                y2: clamp(max(y1, y2), imageHeight)
            ))
            if boxes.count >= maxBoxes { break }
        }
        return boxes
    }

    /// Scale and padding of the aspect-fit resize Vision applies (`.scaleFit`).
    func letterbox(imageWidth: Double, imageHeight: Double) -> (gain: Double, padX: Double, padY: Double)? {
        let modelWidth = Double(modelWidth)
        let modelHeight = Double(modelHeight)
        guard modelWidth > 0, modelHeight > 0, imageWidth > 0, imageHeight > 0 else { return nil }
        let gain = min(modelHeight / imageHeight, modelWidth / imageWidth)
        guard gain > 0 else { return nil }
        let resizedWidth = (imageWidth * gain).rounded()
        let resizedHeight = (imageHeight * gain).rounded()
        let padX = ((modelWidth - resizedWidth) / 2 - 0.1).rounded()
        let padY = ((modelHeight - resizedHeight) / 2 - 0.1).rounded()
        return (gain, padX, padY)
    }
}
