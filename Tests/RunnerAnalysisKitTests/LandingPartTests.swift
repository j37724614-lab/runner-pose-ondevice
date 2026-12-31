import Foundation
import LongJumpKit
import RunnerPoseKit
import XCTest
@testable import RunnerAnalysisKit

final class LandingPartTests: XCTestCase {
    /// 180 frames at 60 fps with sound, a key frame every 30, stored in another order than shown;
    /// where each frame is in the file, in shown order, comes from ffprobe:
    /// ffprobe -select_streams v -show_entries packet=pts,pos,size,flags -of csv=p=0
    static let video = fixture("key_frame_every_30.mp4")

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAnExcerptIsTheFilesOwnBytesOfItsStart() throws {
        let file = try Data(contentsOf: Self.video), packets = try Self.packets()
        let excerpt = try XCTUnwrap(try VideoExcerpt(startOf: Self.video))
        XCTAssertEqual(excerpt.fileSize, file.count)
        var isThere = [Bool](repeating: false, count: file.count)
        for piece in excerpt.pieces {
            XCTAssertEqual(piece.data, file[piece.offset..<(piece.offset + piece.data.count)])
            for index in piece.data.indices { isThere[piece.offset + index] = true }
        }
        // the first frame with the 16 after it
        let needed = Array(0...16)
        XCTAssertTrue(needed.allSatisfy { packets[$0].allSatisfy { isThere[$0] } })
        // 18 is stored before 16
        let sent = packets.indices.filter { packets[$0].allSatisfy { isThere[$0] } }
        XCTAssertEqual(sent, needed + [18])
        // the file's index, which is behind the frames
        XCTAssertTrue(isThere[(try XCTUnwrap(packets.map(\.upperBound).max()) + 1000)...].allSatisfy { $0 })
    }

    func testAFileThatIsNoWholeVideoHasNoExcerpt() throws {
        let file = try Data(contentsOf: Self.video)
        for (name, bytes) in [("cut", file.prefix(file.count / 2)), ("text", Data("not a video".utf8)), ("empty", Data())] {
            let url = directory.appendingPathComponent(name)
            try bytes.write(to: url)
            XCTAssertNil(try VideoExcerpt(startOf: url), name)
        }
    }

    func testTheLandingIsFromAQuarterSecondBeforeUntilTheAthleteIsUp() throws {
        let jump = SyntheticJump.poses()
        let landing = try XCTUnwrap(LandingPart.landing(in: jump))
        XCTAssertTrue((SyntheticJump.landing - 20...SyntheticJump.landing - 11).contains(landing.lowerBound), "\(landing)")
        XCTAssertTrue((SyntheticJump.isUp...SyntheticJump.isUp + 25).contains(landing.upperBound), "\(landing)")
        // a gap in the skeletons does not shift the frame numbers
        let gap = try XCTUnwrap(LandingPart.landing(in: SyntheticJump.poses(missing: 40..<44)))
        XCTAssertLessThanOrEqual(abs(gap.lowerBound - landing.lowerBound), 1)
        XCTAssertLessThanOrEqual(abs(gap.upperBound - landing.upperBound), 1)
    }

    func testARunHasNoLanding() {
        XCTAssertNil(LandingPart.landing(in: []))
        XCTAssertNil(LandingPart.landing(in: Array(SyntheticJump.poses().prefix(1))))
        XCTAssertNil(LandingPart.landing(in: Array(SyntheticJump.poses().prefix(SyntheticJump.takeoff - 20))))
    }

    func testAFrameWithoutADetectionIsLookedAtBetweenItsNeighbours() {
        var poses = Array(SyntheticJump.poses()[0..<9])
        poses[0].bbox = nil
        poses[3].bbox = nil
        poses[4].bboxExtrapolated = true
        poses[4].bbox?.x1 = 0
        poses[8].bbox = nil
        let looks = LandingPart.looks(at: 0...8, in: poses)
        XCTAssertEqual(looks.map(\.frame), Array(0...8))
        XCTAssertEqual(looks.map(\.seconds), poses.map(\.timestampSeconds))
        XCTAssertNil(looks[0].box) // nothing before it
        XCTAssertNil(looks[8].box)
        // the runner moves 10 px a frame
        XCTAssertEqual(looks[1...7].map { $0.box!.x1 }, (1...7).map { 50 + 10 * Double($0) })
        XCTAssertEqual(LandingPart.looks(at: 2...3, in: poses).map(\.box), [looks[2].box, looks[3].box])
    }

    func testAPartIsReadBackAsItWas() async throws {
        let poses = SyntheticJump.poses()
        let made = try await LandingPart(poses: poses, camera: Self.camera(), outliner: SquareOutlines())
        let part = try XCTUnwrap(made)
        let url = try part.write(into: directory.appendingPathComponent("parts"), requestID: UUID())
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        // what Server's utils/early_result.py and core/longjump/given_outlines.py read
        XCTAssertEqual(json["format"] as? Int, 2)
        let outlines = try XCTUnwrap(json["outlines"] as? [String: Any])
        XCTAssertEqual([outlines["width"], outlines["height"]] as? [Int], [640, 360])
        let seen = try XCTUnwrap(outlines["frames"] as? [[String: Any]])
        XCTAssertEqual(seen.map { $0["frame"] as? Int }, Array(try XCTUnwrap(LandingPart.landing(in: poses))))
        XCTAssertEqual(seen[0]["roi"] as? [Int], [0, 0, 2, 2])
        XCTAssertEqual(seen[0]["runs"] as? [Int], [1, 2, 1])
        XCTAssertNil(seen[1]["runs"]) // no runner found
        XCTAssertEqual((json["frames"] as? [[String: Any]])?.last?["source_frame"] as? Int, poses.last?.sourceFrame)
        let video = try XCTUnwrap(json["video"] as? [String: Any])
        XCTAssertEqual(video["fileSize"] as? Int, part.video.fileSize)
        let piece = try XCTUnwrap((video["pieces"] as? [[String: Any]])?.first)
        XCTAssertEqual(piece["offset"] as? Int, 0)
        XCTAssertEqual((piece["data"] as? String).flatMap { Data(base64Encoded: $0) }, part.video.pieces[0].data)
    }

    /// 100 px of the synthetic jump's picture are a metre, the sand begins at x = 1500; the foot stands at
    /// x = 1250 and lands at x = 1700. The line decides the foul, the measured offset the distance.
    func testThePhoneMeasuresTheJumpFromTheMarkedPit() async throws {
        var poses = SyntheticJump.poses()
        for frame in SyntheticJump.takeoff - 10..<SyntheticJump.takeoff + 4 { // the foot stands on the board
            for (joint, name) in AnalysisCoordinateSystem.wholeBody23JointOrder.enumerated()
            where ["left_ankle", "left_big_toe", "left_small_toe", "left_heel"].contains(name) {
                poses[frame].joints[joint].x = 1250
                poses[frame].joints[joint].y = 700
            }
        }
        let jumper = poses
        func measured(lineAt x: Double) async throws -> JSONValue? {
            let pit = AnalysisPit(
                imagePoints: [[1500, 600], [1900, 600], [1900, 800], [1500, 800]].map { AnalysisPoint(x: $0[0], y: $0[1]) },
                worldPointsM: [[0, 0], [4, 0], [4, 2], [0, 2]].map { AnalysisPoint(x: $0[0], y: $0[1]) },
                boardOffsetM: 2.5,
                takeoffLine: .init(source: "manual", points: [0.5, 0.75].map { AnalysisPoint(x: x / 1920, y: $0) })
            )
            let part = try await LandingPart(
                poses: jumper, camera: Self.camera(pit), outliner: SquareOutlines(),
                firstPicture: { _ in Self.grayPicture }
            )
            let url = try XCTUnwrap(part).write(into: directory, requestID: UUID())
            // where the App reads it
            return try JSONDecoder().decode([String: JSONValue].self, from: Data(contentsOf: url))["result"]
        }
        let jump = try await measured(lineAt: 1270)
        XCTAssertEqual(jump?["status"], "jump")
        XCTAssertEqual(jump?["headline_m"]?.doubleValue, 4.5)
        let foul = try await measured(lineAt: 1230)
        XCTAssertEqual(foul?["status"], "foul")
        XCTAssertEqual(foul?["headline_m"]?.doubleValue, 4.5)
    }

    func testTheLandingIsSentEvenWhenThePhoneCannotMeasureIt() async throws {
        let pit = AnalysisPit(imagePoints: [], worldPointsM: [])
        let unmarked = try await LandingPart(
            poses: SyntheticJump.poses(), camera: Self.camera(), outliner: SquareOutlines(),
            firstPicture: { _ in Self.grayPicture }
        )
        let unreadable = try await LandingPart(
            poses: SyntheticJump.poses(), camera: Self.camera(pit), outliner: SquareOutlines(),
            firstPicture: { throw RunnerPoseError.videoUnreadable($0) }
        )
        for part in [unmarked, unreadable] {
            XCTAssertEqual(part?.outlines.frames.isEmpty, false)
            XCTAssertNil(try XCTUnwrap(part).result)
        }
    }

    // MARK: Fixtures

    private static let grayPicture = PixelImage(
        width: 1920, height: 1080, layout: .bgr, data: [UInt8](repeating: 128, count: 1920 * 1080 * 3)
    )

    private static func camera(_ pit: AnalysisPit? = nil) -> AnalysisCamera {
        AnalysisCamera(
            cameraIndex: 1,
            video: AnalysisVideo(
                uri: video.path, sha256: String(repeating: "0", count: 64), fps: 60, width: 1920, height: 1080,
                frameCount: 280, rotationDegrees: 0
            ),
            pit: pit
        )
    }

    private static func fixture(_ name: String) -> URL {
        Bundle.module.resourceURL!.appendingPathComponent("Fixtures/video_excerpt/\(name)")
    }

    private static func packets() throws -> [Range<Int>] {
        let rows = try String(contentsOf: fixture("key_frame_every_30.packets.csv"), encoding: .utf8)
            .split(separator: "\n").map { $0.split(separator: ",") }
        return rows
            .map { (shown: Int($0[0])!, size: Int($0[1])!, start: Int($0[2])!) }
            .sorted { $0.shown < $1.shown }
            .map { $0.start..<($0.start + $0.size) }
    }
}

/// Stands in for the segmentation model: the same few pixels in every other frame.
struct SquareOutlines: RunnerOutlining {
    func outlines(in video: URL, looks: [RunnerSegmenter.Look]) async throws -> RunnerOutlines {
        RunnerOutlines(width: 640, height: 360, frames: looks.enumerated().map { place, look in
            .init(frame: look.frame, roi: [0, 0, 2, 2], runs: place % 2 == 0 ? [1, 2, 1] : nil)
        })
    }
}

/// A run-up, 40 frames in the air, a landing that stops at once and an athlete who gets up later.
enum SyntheticJump {
    static let takeoff = 120
    static let landing = 160
    static let isUp = 220

    static func poses(missing: Range<Int> = 0..<0) -> [Pose2DFrame] {
        (0..<280).filter { !missing.contains($0) }.map { frame in
            let hipX = 100 + 10 * Double(min(frame, landing))
            let time = Double(frame - takeoff) / Double(landing - takeoff) // 0...1 in the air
            // the feet come down 10 px a frame at the end, 5 % of the body height, as in the field jumps
            let rise = (0...1).contains(time) ? 400 * time * (1 - time) : 0
            let height = (landing..<isUp).contains(frame) ? 100.0 : 200.0
            let feet = 700 - rise
            let joints = AnalysisCoordinateSystem.wholeBody23JointOrder.map { name -> Pose2DJoint in
                let y: Double
                switch name {
                case let name where name.hasSuffix("hip"): y = feet - height / 2
                case let name where name.hasSuffix("knee"): y = feet - height / 4
                case let name where name.contains("ankle") || name.contains("toe") || name.contains("heel"): y = feet
                default: y = feet - height
                }
                return Pose2DJoint(x: hipX, y: y, score: 0.9)
            }
            return Pose2DFrame(
                cameraIndex: 1,
                sourceFrame: frame,
                timestampSeconds: Double(frame) / 60,
                bbox: Pose2DBoundingBox(x1: hipX - 50, y1: feet - height, x2: hipX + 50, y2: feet),
                joints: joints,
                valid: true,
                bboxExtrapolated: false
            )
        }
    }
}
