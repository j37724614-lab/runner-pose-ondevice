import Foundation
import XCTest
@testable import RunnerPoseKit

/// RunnerTrackChoice against Server's core/tracking, on what Server's detector and tracker found in
/// stored long jumps (scripts/parity/dump_runner_choice_fixture.py): runway and pit cameras with
/// bystanders, a runner going right to left, one whose track id changes.
final class RunnerTrackChoiceTests: XCTestCase {
    private struct Camera: Decodable {
        var name = ""
        var fps: Double
        var rangeFrames: Int
        var region: RunnerRegionOfInterest?
        var tracks: RunnerTrackChoice.Tracks = [:]
        var chosen: [Int: BBox] = [:]

        enum CodingKeys: String, CodingKey {
            case fps, frames, chosen
            case rangeFrames = "range_frames", startLine = "start_line", endLine = "end_line"
        }

        /// `[frame, value]`
        private struct Entry<Value: Decodable>: Decodable {
            var frame: Int
            var value: Value
            init(from decoder: Decoder) throws {
                var pair = try decoder.unkeyedContainer()
                frame = try pair.decode(Int.self)
                value = try pair.decode(Value.self)
            }
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            fps = try values.decode(Double.self, forKey: .fps)
            rangeFrames = try values.decode(Int.self, forKey: .rangeFrames)
            if let start = try values.decodeIfPresent([[Double]].self, forKey: .startLine),
               let end = try values.decodeIfPresent([[Double]].self, forKey: .endLine) {
                region = RunnerRegionOfInterest(points: [start[0], end[0], end[1], start[1]].map {
                    RunnerRegionPoint(x: $0[0], y: $0[1])
                })
            }
            func box(_ edges: ArraySlice<Double>) -> BBox {
                let edges = Array(edges)
                return BBox(x1: edges[0], y1: edges[1], x2: edges[2], y2: edges[3])
            }
            for entry in try values.decode([Entry<[[Double]]>].self, forKey: .frames) {
                tracks[entry.frame] = entry.value.map { (Int($0[0]), box($0[1...])) }
            }
            for entry in try values.decode([Entry<[Double]>].self, forKey: .chosen) {
                chosen[entry.frame] = box(entry.value[...])
            }
        }

        var choice: RunnerTrackChoice {
            RunnerTrackChoice(fps: fps, frameCount: rangeFrames, region: region)
        }
    }

    private func cameras() throws -> [Camera] {
        let folder = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/runner_choice", withExtension: nil))
        return try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
            .map {
                var camera = try JSONDecoder().decode(Camera.self, from: Data(contentsOf: $0))
                camera.name = $0.lastPathComponent
                return camera
            }
    }

    func testFollowsWhomServerFollows() throws {
        let cameras = try cameras()
        XCTAssertGreaterThanOrEqual(cameras.count, 5)
        for camera in cameras {
            let boxes = camera.choice.runnerBoxes(in: camera.tracks)
            XCTAssertEqual(boxes.keys.sorted(), camera.chosen.keys.sorted(), camera.name)
            XCTAssertEqual(boxes, camera.chosen, camera.name)
        }
    }

    func testTheTallestPersonIsNotTheRunnerAtThePit() throws {
        for camera in try cameras() where camera.name.hasSuffix("cam2.json") {
            let first = try XCTUnwrap(camera.tracks.min { $0.key < $1.key })
            let tallest = try XCTUnwrap(first.value.max { $0.box.height < $1.box.height })
            XCTAssertNotEqual(camera.choice.runnerBoxes(in: camera.tracks)[first.key], tallest.box, camera.name)
        }
    }

    func testAShortGapGoesToWhoeverIsWhereTheRunnerShouldBe() {
        var tracks: RunnerTrackChoice.Tracks = [:]
        for frame in 0..<100 {
            let x = Double(100 + 10 * frame)
            let runner = BBox(x1: x, y1: 100, x2: x + 50, y2: 300)
            let bystander = BBox(x1: 1500, y1: 100, x2: 1560, y2: 320)
            tracks[frame] = [(frame == 40 ? 9 : 1, runner), (2, bystander)]
        }
        tracks[60] = [(2, tracks[60]![1].box)]
        let boxes = RunnerTrackChoice(fps: 60, frameCount: 100, region: nil).runnerBoxes(in: tracks)
        XCTAssertEqual(boxes[40]?.x1, 500)
        XCTAssertNil(boxes[60])
        XCTAssertEqual(boxes.count, 99)
    }

    func testNobodyTrackedIsNobody() {
        XCTAssertTrue(RunnerTrackChoice(fps: 60, frameCount: 10, region: nil).runnerBoxes(in: [:]).isEmpty)
    }
}
