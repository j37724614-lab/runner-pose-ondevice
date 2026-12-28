import XCTest
@testable import RunnerPoseKit

/// Expected boxes: Ultralytics 8.4.21 `ultralytics.utils.ops.scale_boxes((640, 640), boxes, (h, w))`,
/// the mapping Server's detector uses, for the same model-space boxes.
final class YOLOEnd2EndDecoderTests: XCTestCase {
    private let decoder = YOLOEnd2EndDecoder(modelWidth: 640, modelHeight: 640, confidenceThreshold: 0.45)

    /// Rows of x1, y1, x2, y2 in the 640 × 640 letterboxed input.
    private let modelBoxes: [[Float]] = [
        [100, 150, 300, 500],
        [0, 0, 640, 640],
        [320.25, 330.5, 333.75, 401.125],
    ]

    func testBoxesMapBackLikeServerForLandscapeAndPortrait() {
        let cases: [(width: Double, height: Double, expected: [[Double]])] = [
            (1280, 720, [[200, 20, 600, 720], [0, 0, 1280, 720], [640.5, 381, 667.5, 522.25]]),
            (1920, 1080, [[300, 30, 900, 1080], [0, 0, 1920, 1080], [960.75, 571.5, 1001.25, 783.375]]),
            (720, 1280, [[0, 300, 320, 1000], [0, 0, 720, 1280], [360.5, 661, 387.5, 802.25]]),
            (301, 173, [
                [47.031253814697266, 6.584375381469727, 141.09375, 171.19375610351562],
                [0, 0, 301, 173],
                [150.61758422851562, 91.47578430175781, 156.96681213378906, 124.69160461425781],
            ]),
        ]
        for c in cases {
            let boxes = decode(modelBoxes.map { $0 + [0.9, 0] }, width: c.width, height: c.height)
            XCTAssertEqual(boxes.count, 3)
            for (box, expected) in zip(boxes, c.expected) {
                // Server's tensors are Float32; 1e-3 px covers that.
                for (got, want) in zip([box.x1, box.y1, box.x2, box.y2], expected) {
                    XCTAssertEqual(got, want, accuracy: 1e-3, "\(Int(c.width))x\(Int(c.height))")
                }
            }
        }
    }

    /// The same mapping for the wide input: `scale_boxes((384, 640), boxes, (1080, 1920))`.
    func testBoxesOfTheWideInputMapBack() {
        let wide = YOLOEnd2EndDecoder(modelWidth: 640, modelHeight: 384, confidenceThreshold: 0.45)
        let rows: [[Float]] = [[100, 150, 300, 350, 0.9, 0], [320.25, 230.5, 333.75, 301.125, 0.9, 0]]
        let boxes = wide.decode(rows: 2, fields: 6, imageWidth: 1920, imageHeight: 1080) { rows[$0][$1] }
        XCTAssertEqual(boxes.map { [$0.x1, $0.y1, $0.x2, $0.y2] }, [[300, 414, 900, 1014], [960.75, 655.5, 1001.25, 867.375]])
    }

    func testConfidenceMustBeAboveTheThreshold() {
        let rows: [[Float]] = [
            [100, 150, 300, 500, 0.45, 0],   // at the threshold: skipped, as `conf > threshold`
            [100, 150, 300, 500, 0.4501, 0],
        ]
        XCTAssertEqual(decode(rows, width: 1280, height: 720).map(\.confidence), [0.4501])
    }

    func testClassIndexIsKeptAndAtMostThirtyBoxesOfAnyClass() {
        let rows = (0..<40).map { i -> [Float] in [100, 150, 300, 500, 0.9, Float(i % 2)] }
        let boxes = decode(rows, width: 1280, height: 720)
        XCTAssertEqual(boxes.count, 30)
        XCTAssertEqual(boxes.prefix(2).map(\.classIndex), [0, 1])
    }

    func testSwappedCornersAreOrderedAndClampedToTheImage() {
        let boxes = decode([[300, 700, -20, 100, 0.9, 0]], width: 1280, height: 720)
        XCTAssertEqual(boxes.first, .init(classIndex: 0, confidence: 0.9, x1: 0, y1: 0, x2: 600, y2: 720))
    }

    private func decode(_ rows: [[Float]], width: Double, height: Double) -> [YOLOEnd2EndDecoder.Box] {
        decoder.decode(rows: rows.count, fields: 6, imageWidth: width, imageHeight: height) { rows[$0][$1] }
    }
}
