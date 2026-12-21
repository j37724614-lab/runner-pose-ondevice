import Foundation
import XCTest
@testable import RunnerAnalysisKit

final class AnalysisContractExpansionTests: XCTestCase {
    func testKinematicsPolicyAndROIEncodeWithCanonicalKeys() throws {
        let request = AnalysisRequest(
            requestID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            analysisKind: .longJump,
            cameras: [AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "file:///input.mov",
                    sha256: String(repeating: "a", count: 64),
                    fps: 60,
                    width: 1920,
                    height: 1080,
                    frameCount: 600,
                    rotationDegrees: 0
                ),
                calibration: AnalysisCalibration(
                    roiX: [100, 1800],
                    roiY: [700, 900]
                )
            )],
            kinematicsPolicy: AnalysisKinematicsPolicy(
                speedMode: .homography,
                butterworthCutoffHz: 4,
                flatInterpolationEpsilonM: 0.002,
                laneWidthM: 1.25
            )
        )

        let data = try JSONEncoder().encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let policy = try XCTUnwrap(json["kinematics_policy"] as? [String: Any])
        XCTAssertEqual(policy["speed_mode"] as? String, "homography")
        XCTAssertEqual(policy["butterworth_cutoff_hz"] as? Double, 4)
        XCTAssertEqual(policy["flat_interpolation_epsilon_m"] as? Double, 0.002)
        XCTAssertEqual(policy["lane_width_m"] as? Double, 1.25)
        let cameras = try XCTUnwrap(json["cameras"] as? [[String: Any]])
        let calibration = try XCTUnwrap(cameras[0]["calibration"] as? [String: Any])
        XCTAssertEqual(calibration["roi_x"] as? [Double], [100, 1800])
        XCTAssertEqual(calibration["roi_y"] as? [Double], [700, 900])
    }

    func testMissingOptionalKinematicsPolicyDecodesToDocumentedDefaults() throws {
        let request = AnalysisRequest(
            analysisKind: .running,
            cameras: [AnalysisCamera(
                cameraIndex: 0,
                video: AnalysisVideo(
                    uri: "file:///input.mov",
                    sha256: String(repeating: "a", count: 64),
                    fps: 60,
                    width: 1920,
                    height: 1080,
                    frameCount: 600,
                    rotationDegrees: 0
                )
            )]
        )
        var json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(request)) as? [String: Any]
        )
        json.removeValue(forKey: "kinematics_policy")

        let decoded = try JSONDecoder().decode(
            AnalysisRequest.self,
            from: JSONSerialization.data(withJSONObject: json)
        )

        XCTAssertEqual(decoded.kinematicsPolicy, AnalysisKinematicsPolicy())
    }

    /// With homography calibration the pixel series is unavailable. The
    /// kinematics schema still requires those keys (as null); omitting them
    /// made backend ingestion reject every calibrated Local run with 422.
    func testKinematicsFrameEncodesMissingSeriesAsExplicitNull() throws {
        let frame = AnalysisKinematicsFrame(
            cameraIndex: 0,
            cameraFrame: 0,
            sourceFrame: 594,
            absoluteFrame: 0,
            timestampSeconds: 9.91,
            distanceM: 1.2,
            rawDistanceM: nil,
            smoothDistanceM: 1.2,
            speedMPS: 7.5,
            accelerationMPS2: 2.1,
            speedModeUsed: "homography",
            pixelDistanceM: nil,
            pixelSpeedMPS: nil,
            pixelAccelerationMPS2: nil,
            homographyDistanceM: 1.2,
            homographySpeedMPS: 7.5,
            homographyAccelerationMPS2: 2.1,
            imagePointX: 320,
            imagePointY: 800,
            isInterpolated: false,
            interpolationGapLength: 0,
            confidence: 1
        )

        let data = try JSONEncoder().encode(frame)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        for key in ["raw_distance_m", "pixel_distance_m", "pixel_speed_mps", "pixel_acceleration_mps2"] {
            XCTAssertTrue(json[key] is NSNull, "\(key) must be present as null")
        }
        XCTAssertEqual(json.count, 22)
        XCTAssertEqual(try JSONDecoder().decode(AnalysisKinematicsFrame.self, from: data), frame)
    }
}

final class RunTimeTests: XCTestCase {
    /// Server session d23fb76e: 76 tracked frames at 24 fps gave total_time_seconds 3.1667.
    func testRunTimeIsTrackedFramesOverFrameRateLikeServer() throws {
        let result = AnalysisKinematicsResult(
            frames: (0..<76).map { kinematicsFrame(camera: 0, absolute: $0) },
            durationSeconds: 9.9
        )

        let seconds = try XCTUnwrap(result.runTimeSeconds(fpsByCamera: [0: 24]))

        XCTAssertEqual(seconds, 76.0 / 24.0, accuracy: 1e-12)
    }

    /// Each camera's frames last 1/fps of that camera (core/camera_time.sequence_start_times).
    func testRunTimeAddsEachCamerasOwnFrameDuration() throws {
        let result = AnalysisKinematicsResult(
            frames: (0..<3).map { kinematicsFrame(camera: 0, absolute: $0) }
                + [3, 5].map { kinematicsFrame(camera: 1, absolute: $0) },
            durationSeconds: 0
        )

        let seconds = try XCTUnwrap(result.runTimeSeconds(fpsByCamera: [0: 24, 1: 60]))

        // Frame 4 has no sample and stays with camera 1.
        XCTAssertEqual(seconds, 3.0 / 24.0 + 3.0 / 60.0, accuracy: 1e-12)
    }

    func testRunTimeIsMissingWithoutFramesOrFrameRate() {
        XCTAssertNil(AnalysisKinematicsResult(frames: [], durationSeconds: 1).runTimeSeconds(fpsByCamera: [0: 24]))
        XCTAssertNil(AnalysisKinematicsResult(
            frames: [kinematicsFrame(camera: 0, absolute: 0)],
            durationSeconds: 1
        ).runTimeSeconds(fpsByCamera: [:]))
    }

    private func kinematicsFrame(camera: Int, absolute: Int) -> AnalysisKinematicsFrame {
        AnalysisKinematicsFrame(
            cameraIndex: camera,
            cameraFrame: absolute,
            sourceFrame: absolute,
            absoluteFrame: absolute,
            timestampSeconds: 0,
            distanceM: 0,
            rawDistanceM: nil,
            smoothDistanceM: 0,
            speedMPS: 0,
            accelerationMPS2: 0,
            speedModeUsed: "homography",
            pixelDistanceM: nil,
            pixelSpeedMPS: nil,
            pixelAccelerationMPS2: nil,
            homographyDistanceM: nil,
            homographySpeedMPS: nil,
            homographyAccelerationMPS2: nil,
            imagePointX: 0,
            imagePointY: 0,
            isInterpolated: false,
            interpolationGapLength: 0,
            confidence: 1
        )
    }
}
