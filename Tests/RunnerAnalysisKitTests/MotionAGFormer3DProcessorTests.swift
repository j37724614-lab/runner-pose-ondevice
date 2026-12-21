import Foundation
import XCTest
@testable import RunnerAnalysisKit

final class MotionAGFormer3DProcessorTests: XCTestCase {
    func testEndToEndProcessorRestoresOriginalFrameIdentity() async throws {
        let processor = MotionAGFormer3DProcessor(predictor: EchoMotionPredictor())
        let request = AnalysisRequest(
            analysisKind: .longJump,
            cameras: [
                AnalysisCamera(
                    cameraIndex: 0,
                    video: AnalysisVideo(
                        uri: "/tmp/input.mov",
                        sha256: String(repeating: "a", count: 64),
                        fps: 60,
                        width: 1000,
                        height: 500,
                        frameCount: 100,
                        rotationDegrees: 0
                    )
                ),
            ]
        )

        let result = try await processor.process(
            pose2D: Analysis2DResult(frames: [wholeBodyFrame()], durationSeconds: 0),
            request: request
        )

        XCTAssertEqual(result.frames.count, 1)
        XCTAssertEqual(result.frames[0].cameraIndex, 0)
        XCTAssertEqual(result.frames[0].sourceFrame, 42)
        XCTAssertEqual(result.frames[0].timestampSeconds, 0.7)
        XCTAssertEqual(result.frames[0].joints.count, 17)
        XCTAssertEqual(result.angles[0].sourceFrame, 42)
        XCTAssertEqual(result.models, [])
    }

    func testProcessorReportsPredictorModel() async throws {
        let model = AnalysisModelDescriptor(
            name: "MotionAGFormerSmall81",
            sha256: String(repeating: "c", count: 64),
            computeUnits: "all"
        )
        let processor = MotionAGFormer3DProcessor(predictor: EchoMotionPredictor(model: model))
        let request = AnalysisRequest(
            analysisKind: .running,
            cameras: [
                AnalysisCamera(
                    cameraIndex: 0,
                    video: AnalysisVideo(
                        uri: "/tmp/input.mov",
                        sha256: String(repeating: "a", count: 64),
                        fps: 60,
                        width: 1000,
                        height: 500,
                        frameCount: 100,
                        rotationDegrees: 0
                    )
                ),
            ]
        )

        let result = try await processor.process(
            pose2D: Analysis2DResult(frames: [wholeBodyFrame()], durationSeconds: 0),
            request: request
        )

        XCTAssertEqual(result.models, [model])
    }

    func testRunnerIsLiftedInServersPersonCentredCropNotTheFullFrame() async throws {
        // Every joint on one point 20 px below the centre of a 60x80 box in a 1280x720 frame.
        // Crop side ceil(max(80, 60 / 0.75) * 1.25) = 100, crop corner (590, 310), so the point
        // sits at (50, 70) in the crop and normalises to (0, 0.4). Full-frame normalisation
        // gave (0, -0.0) with the runner a tenth of the input.
        let processor = MotionAGFormer3DProcessor(predictor: EchoMotionPredictor())
        var request = AnalysisRequest(analysisKind: .running, cameras: [])
        request.cameras = [AnalysisCamera(
            cameraIndex: 0,
            video: AnalysisVideo(
                uri: "/tmp/input.mov",
                sha256: String(repeating: "a", count: 64),
                fps: 24,
                width: 1280,
                height: 720,
                frameCount: 10,
                rotationDegrees: 0
            )
        )]
        let frame = Pose2DFrame(
            cameraIndex: 0,
            sourceFrame: 5,
            timestampSeconds: 0.2,
            bbox: Pose2DBoundingBox(x1: 610, y1: 320, x2: 670, y2: 400),
            joints: Array(repeating: Pose2DJoint(x: 640, y: 380, score: 0.9), count: 23),
            valid: true,
            bboxExtrapolated: false
        )

        let result = try await processor.process(
            pose2D: Analysis2DResult(frames: [frame], durationSeconds: 0),
            request: request
        )

        let pelvis = try XCTUnwrap(result.frames.first?.joints.first)
        XCTAssertEqual(pelvis.x, 0, accuracy: 1e-6)
        XCTAssertEqual(pelvis.y, 0.4, accuracy: 1e-6)
    }

    func testRunnerCropFollowsServerSideAndStaysInsideTheImage() throws {
        func frame(_ centreX: Double, width: Double = 60, height: Double = 80) -> Pose2DFrame {
            Pose2DFrame(
                cameraIndex: 0,
                sourceFrame: 0,
                timestampSeconds: 0,
                bbox: Pose2DBoundingBox(
                    x1: centreX - width / 2, y1: 300, x2: centreX + width / 2, y2: 300 + height
                ),
                joints: [],
                valid: true,
                bboxExtrapolated: false
            )
        }
        // One oversized box among forty does not widen the crop.
        let frames = Array(repeating: frame(640), count: 39) + [frame(640, width: 120, height: 160)]

        let crop = try XCTUnwrap(MotionAGFormer3DProcessor.RunnerCrop(
            frames: frames,
            imageWidth: 1280,
            imageHeight: 720
        ))

        XCTAssertEqual(crop.side, 100)
        XCTAssertEqual(crop.origin(for: frame(640)).x, 590)
        XCTAssertEqual(crop.origin(for: frame(640)).y, 290)
        XCTAssertEqual(crop.origin(for: frame(20)).x, 0)
        XCTAssertEqual(crop.origin(for: frame(1270)).x, 1180)
    }

    func testWholeBody23ConversionMatchesServerH36MJointSides() {
        let frame = wholeBodyFrame()

        let converted = MotionAGFormer3DProcessor.convertWholeBody23ToH36M17(frame)

        XCTAssertEqual(converted.metadata.sourceFrame, 42)
        XCTAssertEqual(converted.values.count, 17 * 3)
        assertJoint(converted.values, index: 11, equalsWholeBodyJoint: 5)
        assertJoint(converted.values, index: 12, equalsWholeBodyJoint: 7)
        assertJoint(converted.values, index: 13, equalsWholeBodyJoint: 9)
        assertJoint(converted.values, index: 14, equalsWholeBodyJoint: 6)
        assertJoint(converted.values, index: 15, equalsWholeBodyJoint: 8)
        assertJoint(converted.values, index: 16, equalsWholeBodyJoint: 10)
    }

    func testShortSequenceResamplingRetainsEveryOriginalSourceFrame() {
        let frames = (0..<3).map { index in
            MotionAGFormer3DProcessor.H36M2DFrame(
                metadata: .init(cameraIndex: 0, sourceFrame: 10 + index, timestampSeconds: Double(index)),
                values: Array(repeating: Float(index), count: 17 * 3)
            )
        }

        let windows = MotionAGFormer3DProcessor.windows(frames: frames)

        XCTAssertEqual(windows.count, 1)
        XCTAssertEqual(windows[0].padded.count, 81)
        XCTAssertEqual(windows[0].outputPositions, [0, 27, 54])
        XCTAssertEqual(windows[0].outputPositions.map {
            windows[0].padded[$0].metadata.sourceFrame
        }, [10, 11, 12])
    }

    /// A 7 s, 24 fps run is about 170 frames: Server's turn_into_clips cuts it into
    /// 81 + 81 + 8, and resamples the last 8 up to 81.
    func testLongRunIsCutIntoServersEightyOneFrameClips() {
        let frames = (0..<170).map { index in
            MotionAGFormer3DProcessor.H36M2DFrame(
                metadata: .init(cameraIndex: 0, sourceFrame: index, timestampSeconds: Double(index) / 24),
                values: Array(repeating: Float(index), count: 17 * 3)
            )
        }

        let windows = MotionAGFormer3DProcessor.windows(frames: frames)

        XCTAssertEqual(windows.map(\.original.count), [81, 81, 8])
        XCTAssertEqual(windows.map(\.padded.count), [81, 81, 81])
        XCTAssertEqual(windows[2].outputPositions, [0, 11, 21, 31, 41, 51, 61, 71])
        let lifted = windows.flatMap { window in
            window.outputPositions.map { window.padded[$0].metadata.sourceFrame }
        }
        XCTAssertEqual(lifted, Array(0..<170))
    }

    func testFlipIsItsOwnInverse() {
        let values = (0..<CoreMLMotionAGFormerPredictor.elementCount).map { Float($0) }
        XCTAssertEqual(MotionAGFormer3DProcessor.unflip(
            MotionAGFormer3DProcessor.flip(values)
        ), values)
    }

    func testAngleCalculationRetainsRawValuesAndComputesRightAngle() throws {
        var joints = Array(repeating: Pose3DJoint(x: 0, y: 0, z: 0), count: 17)
        joints[4] = Pose3DJoint(x: 0, y: 1, z: 0)
        joints[5] = Pose3DJoint(x: 0, y: 0, z: 0)
        joints[6] = Pose3DJoint(x: 1, y: 0, z: 0)
        let frame = Pose3DFrame(cameraIndex: 0, sourceFrame: 9, timestampSeconds: 0.3, joints: joints)

        let angles = AnalysisAngleCalculator.compute(frames: [frame])

        XCTAssertEqual(try XCTUnwrap(angles[0].rawValuesDegrees?["left_knee_angle"]), 90, accuracy: 1e-8)
        XCTAssertEqual(try XCTUnwrap(angles[0].valuesDegrees["left_knee_angle"]), 90, accuracy: 1e-8)
    }

    func testSavitzkyGolayPreservesConstantSeries() {
        let values = Array(repeating: 37.5, count: 31)
        let smoothed = AnalysisAngleCalculator.savitzkyGolay(
            values,
            window: 7,
            polynomialOrder: 3
        )
        for value in smoothed {
            XCTAssertEqual(value, 37.5, accuracy: 1e-10)
        }
    }
}

private struct EchoMotionPredictor: MotionAGFormerPredicting {
    var model: AnalysisModelDescriptor?
    func predict(input: [Float]) async throws -> [Float] { input }
}

private func wholeBodyFrame() -> Pose2DFrame {
    var joints: [Pose2DJoint] = []
    joints.reserveCapacity(23)
    for index in 0..<23 {
        joints.append(Pose2DJoint(
            x: Double(index * 10),
            y: Double(index * 10 + 1),
            score: Double(index) / 100
        ))
    }
    return Pose2DFrame(
        cameraIndex: 0,
        sourceFrame: 42,
        timestampSeconds: 0.7,
        bbox: Pose2DBoundingBox(x1: 0, y1: 0, x2: 100, y2: 100),
        joints: joints,
        valid: true,
        bboxExtrapolated: false
    )
}

private func assertJoint(
    _ values: [Float],
    index: Int,
    equalsWholeBodyJoint sourceIndex: Int,
    file: StaticString = #filePath,
    line: UInt = #line
) {
    XCTAssertEqual(values[index * 3], Float(sourceIndex * 10), file: file, line: line)
    XCTAssertEqual(values[index * 3 + 1], Float(sourceIndex * 10 + 1), file: file, line: line)
    XCTAssertEqual(values[index * 3 + 2], Float(sourceIndex) / 100, file: file, line: line)
}
