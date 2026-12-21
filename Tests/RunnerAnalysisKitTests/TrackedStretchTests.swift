import XCTest
@testable import RunnerAnalysisKit

final class TrackedStretchTests: XCTestCase {
    /// Session d23fb76e, running right to left: the iPad found the runner on frames 18-99
    /// (86 missed); Server tracked 23-98. The iPad's own boxes give Server's stretch: frame 22
    /// is 0.5 px short of the start line and frame 99 is 2.3 px past the end line.
    func testIPadRunIsCutToServersStretch() {
        let request = sessionRequest().turningAround(cameraIndices: [0])
        let boxes: [Int: Pose2DBoundingBox] = [
            18: .init(x1: 1119, y1: 366.5, x2: 1162, y2: 444.5),
            22: .init(x1: 1079, y1: 362.5, x2: 1139, y2: 445),
            23: .init(x1: 1063, y1: 360, x2: 1135, y2: 442.5),
            60: .init(x1: 600, y1: 340, x2: 660, y2: 440),
            97: .init(x1: 98.9375, y1: 334, x2: 157.875, y2: 432),
            98: .init(x1: 68.875, y1: 331, x2: 148.5, y2: 431.5),
            99: .init(x1: 60.71875, y1: 330, x2: 142.375, y2: 430.5),
        ]
        let frames = [18, 22, 23, 60, 86, 97, 98, 99].map { source in
            frame(source, box: boxes[source])
        }

        let kept = TrackedStretch.trimmed(result(frames), request: request).frames

        XCTAssertEqual(kept.map(\.sourceFrame), [23, 60, 86, 97, 98])
        XCTAssertFalse(kept[2].valid, "the missed frame between kept frames stays, as Server bridges it")
        XCTAssertNotNil(kept[2].bbox)
        XCTAssertTrue(kept[2].bboxExtrapolated)
    }

    /// Session fc3e06f7: the iPad missed frame 86 between 85 and 87, which Server detected.
    /// Server's interpolation of the same two boxes (np.rint of the integer boxes).
    func testMissedFrameGetsServersInterpolatedBox() {
        let missed = [frame(86, box: nil)]

        let bridged = TrackedStretch.Stretch.bridged(
            missed,
            from: .init(x1: 265.25, y1: 332.5, x2: 338.25, y2: 427.5),
            to: .init(x1: 242.75, y1: 338, x2: 283.75, y2: 433)
        )

        XCTAssertEqual(bridged.map(\.bbox), [.init(x1: 254, y1: 335, x2: 310, y2: 430)])
        XCTAssertEqual(bridged.map(\.bboxExtrapolated), [true])
        XCTAssertEqual(bridged.map(\.valid), [false], "no pose was estimated on the bridged frame")
    }

    func testLongerGapIsInterpolatedEvenly() {
        let bridged = TrackedStretch.Stretch.bridged(
            [frame(2, box: nil), frame(3, box: nil)],
            from: .init(x1: 100.75, y1: 350.5, x2: 140.9, y2: 450.2),
            to: .init(x1: 200.5, y1: 351.9, x2: 241.25, y2: 452.75)
        )

        // numpy: np.rint(left + k / 3 * (right - left)) on the integer boxes, k = 1, 2.
        XCTAssertEqual(bridged.map(\.bbox), [
            .init(x1: 133, y1: 350, x2: 174, y2: 451),
            .init(x1: 167, y1: 351, x2: 207, y2: 451),
        ])
    }

    func testMissedFramesOutsideTheStretchAreDropped() {
        let request = AnalysisRequest(analysisKind: .running, cameras: [camera(0, calibration: leftToRight())])
        let frames = [
            frame(0, box: nil),
            frame(1, box: box(atX: 150)),
            frame(2, box: nil),
            frame(3, box: box(atX: 500)),
            frame(4, box: nil),
            frame(5, box: box(atX: 1200)),
            frame(6, box: box(atX: 600)),
        ]

        let kept = TrackedStretch.trimmed(result(frames), request: request).frames

        // Past the end line stops the camera, even if the runner seems to come back.
        XCTAssertEqual(kept.map(\.sourceFrame), [1, 2, 3])
    }

    func testFramesBehindTheStartLineAreSkippedAndEachCameraUsesItsOwnLines() {
        let request = AnalysisRequest(analysisKind: .running, cameras: [
            camera(0, calibration: leftToRight()),
            camera(1, calibration: nil),
        ])
        let frames = [
            frame(0, box: box(atX: 50)),
            frame(1, box: box(atX: 120)),
            frame(0, camera: 1, box: box(atX: 50)),
            frame(1, camera: 1, box: box(atX: 2000)),
        ]

        let kept = TrackedStretch.trimmed(result(frames), request: request).frames

        XCTAssertEqual(kept.map(\.cameraIndex), [0, 1, 1])
        XCTAssertEqual(kept.map(\.sourceFrame), [1, 0, 1])
    }

    // MARK: - helpers

    /// The lines clicked for session d23fb76e (analysis_job.json); the runner ran right to left.
    private func sessionRequest() -> AnalysisRequest {
        AnalysisRequest(analysisKind: .running, cameras: [camera(0, calibration: AnalysisCalibration(
            startLine: [
                AnalysisPoint(x: 172.84671532846716, y: 421.3722627737225),
                AnalysisPoint(x: 33.63503649635037, y: 442.8613138686131),
            ],
            endLine: [
                AnalysisPoint(x: 1044.5547445255474, y: 433.5182481751825),
                AnalysisPoint(x: 1172.5547445255474, y: 451.2700729927007),
            ],
            distanceM: 20
        ))])
    }

    /// Vertical lines at x = 100 (start) and x = 1100 (end).
    private func leftToRight() -> AnalysisCalibration {
        AnalysisCalibration(
            startLine: [AnalysisPoint(x: 100, y: 300), AnalysisPoint(x: 100, y: 600)],
            endLine: [AnalysisPoint(x: 1100, y: 300), AnalysisPoint(x: 1100, y: 600)],
            distanceM: 10
        )
    }

    private func box(atX x: Double) -> Pose2DBoundingBox {
        Pose2DBoundingBox(x1: x - 20, y1: 350, x2: x + 20, y2: 450)
    }

    private func frame(_ source: Int, camera: Int = 0, box: Pose2DBoundingBox?) -> Pose2DFrame {
        Pose2DFrame(
            cameraIndex: camera,
            sourceFrame: source,
            timestampSeconds: Double(source) / 24,
            bbox: box,
            joints: [],
            valid: box != nil,
            bboxExtrapolated: false
        )
    }

    private func result(_ frames: [Pose2DFrame]) -> Analysis2DResult {
        Analysis2DResult(frames: frames, durationSeconds: 0)
    }

    private func camera(_ index: Int, calibration: AnalysisCalibration?) -> AnalysisCamera {
        AnalysisCamera(
            cameraIndex: index,
            video: AnalysisVideo(
                uri: "/tmp/input.mov",
                sha256: String(repeating: "a", count: 64),
                fps: 24,
                width: 1280,
                height: 720,
                frameCount: 173,
                rotationDegrees: 0
            ),
            calibration: calibration
        )
    }
}
