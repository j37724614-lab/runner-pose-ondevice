import Foundation
import RunnerPoseKit

/// Does running the detector and the pose model at the same time pay off on this device, with the
/// 2D unchanged? One fixed video with fixed anchors, run in turns at `maxInFlight` 1 and 3.
///
/// Every run's 2D must equal, exactly, what the iPad gave before the change (the case file), and
/// every run's poses must equal the first run's. Turns alternate which depth goes first, so
/// warming up over the check does not favour one of them.
struct SpeedCheck {
    static let videoName = "speed_check.mp4"
    static let caseName = "speed_check.json"
    /// Launch argument that starts the check; the name of its result file may follow.
    static let launchArgument = "speed-check"

    /// scripts/fixed_run/cases/*_ipad.json
    struct Case: Decodable {
        struct Before: Decodable {
            var seconds: [Double]
        }
        struct Frame: Decodable {
            var frame: Int
            var box: [Double]
            /// x, y, score per joint, in `JointName` order.
            var joints: [[Double]]
        }
        var name: String
        /// Start line top, end line top, end line bottom, start line bottom; 0...1 of the frame.
        var anchors: [[Double]]
        var before: Before
        /// First and last frame that came out before the change; every one between them did too,
        /// each with a detected runner.
        var emitted: [Int]
        /// The frames between the lines, the only ones whose 2D was recorded.
        var frames: [Frame]
    }

    private struct Run {
        var depth: Int
        var report: BenchReport
        var beforeDifference: String?
        var firstRunDifference: String?
    }

    /// Where the video and the case are, and where results go.
    var folder: URL
    var depths = [1, 3]
    var rounds = 5

    var isReady: Bool {
        [Self.videoName, Self.caseName].allSatisfy {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
    }

    /// Runs the check and returns its summary.
    func run(progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let video = folder.appendingPathComponent(Self.videoName)
        let fixed = try JSONDecoder().decode(
            Case.self, from: Data(contentsOf: folder.appendingPathComponent(Self.caseName))
        )
        let region = try await region(of: fixed, video: video)

        progress("載入模型")
        var config = Config()
        config.poseModelID = PoseModelCatalog.serverModelID
        let engine = try await RunnerPoseEngine(config: config)
        await engine.warmUp()

        func analyze(depth: Int, index: Int) async throws -> (poses: [RunnerPose], report: BenchReport) {
            await engine.setMaxInFlight(depth)
            let conditions = RunnerPoseEngine.baseConditions(
                videoName: Self.videoName, implementationVariant: "speed-check", runIndex: index
            )
            return try await engine.analyze(video, conditions: conditions, regionOfInterest: region)
        }

        progress("暖機")
        let first = try await analyze(depth: 1, index: 0).poses
        var runs: [Run] = []
        for round in 0..<rounds {
            for depth in round.isMultiple(of: 2) ? depths : depths.reversed() {
                try Task.checkCancellation()
                progress("第 \(runs.count + 1) / \(rounds * depths.count) 次")
                let (poses, report) = try await analyze(depth: depth, index: runs.count + 1)
                runs.append(Run(
                    depth: depth, report: report,
                    beforeDifference: Self.differenceFromBefore(fixed, poses),
                    firstRunDifference: Self.differenceBetweenRuns(first, poses)
                ))
            }
        }
        return summary(of: runs, fixed: fixed, poseCount: first.count)
    }

    // MARK: - Fixed case

    /// The start and end lines in video pixels, as the app builds them from the anchors.
    private func region(of fixed: Case, video: URL) async throws -> RunnerRegionOfInterest {
        let size = try await RunnerPoseEngine.frameSize(of: video)
        return RunnerRegionOfInterest(points: fixed.anchors.map {
            RunnerRegionPoint(x: $0[0] * size.width, y: $0[1] * size.height)
        })
    }

    // MARK: - Comparing 2D

    /// The first way `poses` differs from the recorded run: the frames that came out, in order,
    /// then the box and joints of every frame whose 2D was recorded.
    static func differenceFromBefore(_ fixed: Case, _ poses: [RunnerPose]) -> String? {
        let frames = poses.map(\.frameIndex)
        guard frames == Array(fixed.emitted[0]...fixed.emitted[1]) else {
            return "輸出的影格不同（\(frames.count) 幀，第 \(frames.first ?? -1)～\(frames.last ?? -1) 幀）"
        }
        if let pose = poses.first(where: { !$0.valid || $0.bboxExtrapolated }) {
            return "第 \(pose.frameIndex) 幀沒有找到人"
        }
        let byFrame = Dictionary(uniqueKeysWithValues: poses.map { ($0.frameIndex, $0) })
        for expected in fixed.frames {
            guard let pose = byFrame[expected.frame], let box = pose.bbox else {
                return "第 \(expected.frame) 幀沒有骨架"
            }
            guard [box.x1, box.y1, box.x2, box.y2] == expected.box else {
                return "第 \(expected.frame) 幀的人框不同"
            }
            guard pose.joints.map({ [$0.x, $0.y, $0.score] }) == expected.joints else {
                return "第 \(expected.frame) 幀的關節不同"
            }
        }
        return nil
    }

    /// The first place two runs' poses differ. Numbers are compared by their bits, so a joint the
    /// model does not predict (NaN) equals itself.
    static func differenceBetweenRuns(_ first: [RunnerPose], _ poses: [RunnerPose]) -> String? {
        guard first.map(\.frameIndex) == poses.map(\.frameIndex) else {
            return "輸出的影格不同（\(first.count) 幀和 \(poses.count) 幀）"
        }
        func bits(_ pose: RunnerPose) -> [UInt64] {
            let box = pose.bbox.map { [$0.x1, $0.y1, $0.x2, $0.y2] } ?? []
            return (box + pose.joints.flatMap { [$0.x, $0.y, $0.score] }).map(\.bitPattern)
        }
        for (a, b) in zip(first, poses) where a.valid != b.valid || bits(a) != bits(b) {
            return "第 \(a.frameIndex) 幀不同"
        }
        return nil
    }

    // MARK: - Summary

    private func summary(of runs: [Run], fixed: Case, poseCount: Int) -> String {
        func verdict(_ what: String, _ differences: [String]) -> String {
            differences.isEmpty ? "通過  \(what)" : "沒過  \(what)：\(differences[0])（共 \(differences.count) 次）"
        }
        func seconds(_ depth: Int) -> [Double] {
            runs.filter { $0.depth == depth }.map(\.report.totals.wallClockSeconds)
        }
        var lines = [
            "速度檢查 \(fixed.name)，\(runs[0].report.conditions.deviceModel)，"
                + "iOS \(runs[0].report.conditions.osVersion)，\(runs[0].report.conditions.appBuild)",
            verdict("和修改前相同：輸出第 \(fixed.emitted[0])～\(fixed.emitted[1]) 幀，其中 \(fixed.frames.count) 幀比對座標", runs.compactMap(\.beforeDifference)),
            verdict("每次跑的 2D 完全相同（\(poseCount) 幀）", runs.compactMap(\.firstRunDifference)),
            "",
            "2D 時間，取中位數（最快～最慢）",
            "修改前（12/22 記錄）  \(Self.range(fixed.before.seconds))",
        ]
        for depth in depths {
            let mine = runs.filter { $0.depth == depth }
            func mean(_ stage: StageTimer.Stage) -> Double {
                Self.median(mine.compactMap { $0.report.stages[stage.rawValue]?.mean })
            }
            let stages = mine[0].report.stages
            lines.append((depth == 1 ? "輪流做" : "同時跑（\(depth)）") + "  \(Self.range(seconds(depth)))")
            lines.append(String(
                format: "    找人 %d 次，每次 %.1f 毫秒；姿勢模型 %d 次，每次 %.1f 毫秒",
                stages[StageTimer.Stage.detect.rawValue]?.count ?? 0, mean(.detect),
                stages[StageTimer.Stage.poseInference.rawValue]?.count ?? 0, mean(.poseInference)
            ))
        }
        if let sequential = depths.first, let overlapped = depths.last, sequential != overlapped {
            let (a, b) = (Self.median(seconds(sequential)), Self.median(seconds(overlapped)))
            lines.append(String(format: "同時跑比輪流做%@ %.2f 秒（%.0f%%）", b <= a ? "快" : "慢", abs(a - b), abs(a - b) / a * 100))
        }
        let thermal = Set(runs.flatMap { $0.report.thermal.map(\.state) }).sorted().joined(separator: "、")
        lines.append("溫度狀態：\(thermal)")
        return lines.joined(separator: "\n")
    }

    private static func range(_ values: [Double]) -> String {
        String(format: "%.2f 秒（%.2f～%.2f）", median(values), values.min() ?? 0, values.max() ?? 0)
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
