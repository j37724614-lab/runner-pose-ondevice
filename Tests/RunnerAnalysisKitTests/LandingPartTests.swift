import Foundation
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

    func testAnExcerptIsTheFilesOwnBytesFromTheKeyFrameOn() throws {
        let file = try Data(contentsOf: Self.video), packets = try Self.packets()
        let excerpt = try XCTUnwrap(try VideoExcerpt(of: Self.video, frames: 100...110))
        XCTAssertEqual(excerpt.fileSize, file.count)
        var isThere = [Bool](repeating: false, count: file.count)
        for piece in excerpt.pieces {
            XCTAssertEqual(piece.data, file[piece.offset..<(piece.offset + piece.data.count)])
            for index in piece.data.indices { isThere[piece.offset + index] = true }
        }
        // the first frame with the 16 after it; frame 60 is the last key frame before 100 - 16
        let needed = Array(0...16) + Array(60...126)
        XCTAssertTrue(needed.allSatisfy { packets[$0].allSatisfy { isThere[$0] } })
        // 18 is stored before 16
        let sent = packets.indices.filter { packets[$0].allSatisfy { isThere[$0] } }
        XCTAssertEqual(sent, (needed + [18]).sorted())
        // the file's index, which is behind the frames
        XCTAssertTrue(isThere[(try XCTUnwrap(packets.map(\.upperBound).max()) + 1000)...].allSatisfy { $0 })
    }

    func testAnExcerptEndsWithTheVideo() throws {
        let packets = try Self.packets()
        let excerpt = try XCTUnwrap(try VideoExcerpt(of: Self.video, frames: 170...500))
        let last = packets[179]
        XCTAssertTrue(excerpt.pieces.contains { ($0.offset..<($0.offset + $0.data.count)).contains(last.lowerBound) })
    }

    func testAFileThatIsNoWholeVideoHasNoExcerpt() throws {
        let file = try Data(contentsOf: Self.video)
        for (name, bytes) in [("cut", file.prefix(file.count / 2)), ("text", Data("not a video".utf8)), ("empty", Data())] {
            let url = directory.appendingPathComponent(name)
            try bytes.write(to: url)
            XCTAssertNil(try VideoExcerpt(of: url, frames: 0...1), name)
        }
    }

    func testTheLandingIsShownFromASecondBeforeUntilTheAthleteIsUp() throws {
        let jump = SyntheticJump.poses()
        let landing = try XCTUnwrap(LandingPart.landing(in: jump))
        XCTAssertTrue((SyntheticJump.landing - 65...SyntheticJump.landing - 55).contains(landing.lowerBound), "\(landing)")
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

    func testAPartIsReadBackAsItWas() throws {
        let poses = SyntheticJump.poses()
        let part = try XCTUnwrap(try LandingPart(poses: poses, video: Self.video))
        let url = try part.write(into: directory.appendingPathComponent("parts"), requestID: UUID())
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        // what Server's utils/early_result.py reads
        XCTAssertEqual(json["format"] as? Int, 1)
        XCTAssertEqual(json["landing"] as? [Int], [part.landing.lowerBound, part.landing.upperBound])
        XCTAssertEqual((json["frames"] as? [[String: Any]])?.last?["source_frame"] as? Int, poses.last?.sourceFrame)
        let video = try XCTUnwrap(json["video"] as? [String: Any])
        XCTAssertEqual(video["fileSize"] as? Int, part.video.fileSize)
        let piece = try XCTUnwrap((video["pieces"] as? [[String: Any]])?.first)
        XCTAssertEqual(piece["offset"] as? Int, 0)
        XCTAssertEqual((piece["data"] as? String).flatMap { Data(base64Encoded: $0) }, part.video.pieces[0].data)
    }

    // MARK: Fixtures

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

/// A run-up, 40 frames in the air, a landing that stops at once and an athlete who gets up later.
enum SyntheticJump {
    static let takeoff = 120
    static let landing = 160
    static let isUp = 220

    static func poses(missing: Range<Int> = 0..<0) -> [Pose2DFrame] {
        (0..<280).filter { !missing.contains($0) }.map { frame in
            let hipX = 100 + 10 * Double(min(frame, landing))
            let time = Double(frame - takeoff) / Double(landing - takeoff) // 0...1 in the air
            let rise = (0...1).contains(time) ? 240 * time * (1 - time) : 0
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
