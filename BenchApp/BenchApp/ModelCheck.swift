import CoreML
import Foundation
import RunnerPoseKit

/// The MobileOne students against Mix B on this device: how long each pose model takes, and how far
/// its 2D is from Mix B's on the same frames.
///
/// Uses the speed check's fixed video and start/end lines (Documents/speed_check.mp4 and .json, put
/// there by scripts/fixed_run/ipad_model_check.sh). Every model gets its own engine with the same
/// detector and settings, so only the pose model differs. Rounds rotate the order, so warming up
/// over the check favours none of them. Each model's 2D is also written as JSON, to draw on a
/// computer.
struct ModelCheck {
    static let launchArgument = "model-check"
    static let baseline = PoseModelCatalog.serverModelID
    static let candidates = ["rtmpose_mobileone_s2_halpe26_r6", "rtmpose_mobileone_s4_halpe26_r6"]

    /// Where the video and the case are, and where results go.
    var folder: URL
    var rounds = 3
    /// Predictions per model and pass in the standalone timing.
    var standaloneRuns = 200

    var isReady: Bool { SpeedCheck(folder: folder).isReady }

    private struct Model {
        var id: String
        var engine: RunnerPoseEngine
        var loadSeconds: Double
        var poses: [RunnerPose] = []
        var reports: [BenchReport] = []
    }

    /// Runs the check, writes every model's 2D to `<resultStem>_2d.json` and returns the summary.
    func run(resultStem: String, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let video = folder.appendingPathComponent(SpeedCheck.videoName)
        let fixed = try JSONDecoder().decode(
            SpeedCheck.Case.self, from: Data(contentsOf: folder.appendingPathComponent(SpeedCheck.caseName))
        )
        let size = try await RunnerPoseEngine.frameSize(of: video)
        let region = RunnerRegionOfInterest(points: fixed.anchors.map {
            RunnerRegionPoint(x: $0[0] * size.width, y: $0[1] * size.height)
        })

        // Each pose model alone first, while nothing else holds the Neural Engine: in the app's
        // compute units and with every device allowed, in two passes in opposite order.
        let ids = [Self.baseline] + Self.candidates
        var alone: [PoseModelTiming.Result] = []
        for units in [Config().computeUnits, .all] {
            for (pass, order) in [ids, Array(ids.reversed())].enumerated() {
                for id in order {
                    try Task.checkCancellation()
                    progress("單獨測速（\(PoseModelTiming.unitsName(units))，第 \(pass + 1) 遍）：\(id)")
                    alone.append(try await PoseModelTiming.measure(id: id, units: units, runs: standaloneRuns))
                }
            }
        }

        var models: [Model] = []
        for id in ids {
            progress("載入 \(id)")
            var config = Config()
            config.poseModelID = id
            let clock = ContinuousClock()
            let start = clock.now
            let engine = try await RunnerPoseEngine(config: config)
            await engine.warmUp()
            models.append(Model(id: id, engine: engine, loadSeconds: Self.seconds(start.duration(to: clock.now))))
        }

        func analyze(_ index: Int, run: Int) async throws -> (poses: [RunnerPose], report: BenchReport) {
            let conditions = RunnerPoseEngine.baseConditions(
                videoName: SpeedCheck.videoName, implementationVariant: "model-check", runIndex: run
            )
            return try await models[index].engine.analyze(video, conditions: conditions, regionOfInterest: region)
        }

        // One untimed run each: the 2D to compare, and the first real frames out of the way.
        for index in models.indices {
            progress("暖機 \(models[index].id)")
            let poses = try await analyze(index, run: 0).poses
            models[index].poses = poses
        }
        for round in 0..<rounds {
            for step in models.indices {
                try Task.checkCancellation()
                let index = (step + round) % models.count
                progress("第 \(round + 1) / \(rounds) 輪：\(models[index].id)")
                let report = try await analyze(index, run: round + 1).report
                models[index].reports.append(report)
            }
        }

        try writePoses(of: models, to: folder.appendingPathComponent("\(resultStem)_2d.json"))
        return summary(of: models, fixed: fixed) + "\n\n" + Self.standaloneSummary(alone, runs: standaloneRuns)
    }

    /// Per compute-unit setting and model: the slower pass's median and p90 (the passes run in
    /// opposite order, so the slower one is the fairer), the first load, and the device plan.
    private static func standaloneSummary(_ results: [PoseModelTiming.Result], runs: Int) -> String {
        var lines = ["姿勢模型單獨跑（不跑找人、固定輸入，每遍暖機 20 次後量 \(runs) 次，兩遍順序相反，取較慢的一遍）"]
        var unitsSeen: [String] = []
        for r in results where !unitsSeen.contains(r.units) { unitsSeen.append(r.units) }
        var idsSeen: [String] = []
        for r in results where !idsSeen.contains(r.id) { idsSeen.append(r.id) }
        for units in unitsSeen {
            lines.append("\(units)：")
            for id in idsSeen {
                let mine = results.filter { $0.units == units && $0.id == id }
                guard let slower = mine.max(by: { $0.medianMs < $1.medianMs }), let first = mine.first else { continue }
                lines.append(String(format: "    %@：中位數 %.2f 毫秒，最慢 10%% %.2f 毫秒，載入 %.2f 秒",
                                    id, slower.medianMs, slower.p90Ms, first.loadSeconds))
                if let plan = first.plan { lines.append("      運算分配：\(plan)") }
            }
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Comparing 2D

    private static let groups: [(name: String, joints: [JointName])] = [
        ("髖", [.leftHip, .rightHip]),
        ("膝", [.leftKnee, .rightKnee]),
        ("踝", [.leftAnkle, .rightAnkle]),
        ("腳", [.leftBigToe, .leftSmallToe, .leftHeel, .rightBigToe, .rightSmallToe, .rightHeel]),
    ]

    private struct Agreement {
        /// Frames where both models have a pose.
        var frames = 0
        /// Frames only one of them has.
        var unmatched = 0
        /// Per group: distances to Mix B's joints, as a share of Mix B's box height.
        var distances: [[Double]] = Array(repeating: [], count: ModelCheck.groups.count)
        /// Frames whose left and right ankles (knees) are clearly the other way round from Mix B's.
        var ankleSwaps = 0
        var kneeSwaps = 0
    }

    private static func agreement(_ base: [RunnerPose], _ other: [RunnerPose]) -> Agreement {
        func usable(_ pose: RunnerPose) -> Bool {
            pose.valid && pose.bbox != nil && pose.joints.count == JointName.allCases.count
        }
        let mine = Dictionary(uniqueKeysWithValues: other.filter(usable).map { ($0.frameIndex, $0) })
        var result = Agreement()
        result.unmatched = Set(mine.keys).symmetricDifference(base.filter(usable).map(\.frameIndex)).count
        for a in base where usable(a) {
            guard let b = mine[a.frameIndex], let box = a.bbox else { continue }
            let height = box.y2 - box.y1
            guard height > 0 else { continue }
            result.frames += 1
            func distance(_ p: Joint, _ q: Joint) -> Double? {
                let d = hypot(p.x - q.x, p.y - q.y) / height
                return d.isFinite ? d : nil
            }
            for (g, group) in groups.enumerated() {
                for joint in group.joints {
                    if let d = distance(a.joints[joint.rawValue], b.joints[joint.rawValue]) {
                        result.distances[g].append(d)
                    }
                }
            }
            func swapped(_ left: JointName, _ right: JointName) -> Bool {
                guard let ll = distance(a.joints[left.rawValue], b.joints[left.rawValue]),
                      let rr = distance(a.joints[right.rawValue], b.joints[right.rawValue]),
                      let lr = distance(a.joints[left.rawValue], b.joints[right.rawValue]),
                      let rl = distance(a.joints[right.rawValue], b.joints[left.rawValue])
                else { return false }
                return lr + rl < (ll + rr) / 2
            }
            if swapped(.leftAnkle, .rightAnkle) { result.ankleSwaps += 1 }
            if swapped(.leftKnee, .rightKnee) { result.kneeSwaps += 1 }
        }
        return result
    }

    // MARK: - Output

    private struct PoseDump: Encodable {
        struct Frame: Encodable {
            var frame: Int
            var box: [Double]?
            /// x, y, score per joint in `JointName` order; null where the model has no value.
            var joints: [[Double?]]
        }
        var model: String
        var frames: [Frame]
    }

    private func writePoses(of models: [Model], to url: URL) throws {
        func value(_ v: Double) -> Double? { v.isFinite ? v : nil }
        let dumps = models.map { model in
            PoseDump(model: model.id, frames: model.poses.map { pose in
                PoseDump.Frame(
                    frame: pose.frameIndex,
                    box: pose.bbox.map { [$0.x1, $0.y1, $0.x2, $0.y2] },
                    joints: pose.joints.map { [value($0.x), value($0.y), value($0.score)] }
                )
            })
        }
        try JSONEncoder().encode(dumps).write(to: url, options: .atomic)
    }

    private func summary(of models: [Model], fixed: SpeedCheck.Case) -> String {
        guard let first = models.first?.reports.first else { return "停止：沒有跑完任何一次" }
        var lines = [
            "模型比較 \(fixed.name)，\(first.conditions.deviceModel)，iOS \(first.conditions.osVersion)，"
                + "\(first.conditions.appBuild)，每個模型 \(rounds) 次",
            "",
            "速度（中位數）",
        ]
        for model in models {
            func stage(_ stage: StageTimer.Stage) -> Double {
                Self.median(model.reports.compactMap { $0.stages[stage.rawValue]?.mean })
            }
            let wall = model.reports.map(\.totals.wallClockSeconds)
            lines.append(model.id)
            lines.append(String(
                format: "    整段 2D %.2f 秒（%.2f～%.2f）；姿勢模型每次 %.1f 毫秒；找人每次 %.1f 毫秒；載入 %.1f 秒",
                Self.median(wall), wall.min() ?? 0, wall.max() ?? 0,
                stage(.poseInference), stage(.detect), model.loadSeconds
            ))
        }
        lines += ["", "和 \(Self.baseline) 的差距（距離佔人框高度：中位數 / 90%）"]
        let base = models[0].poses
        for model in models.dropFirst() {
            let a = Self.agreement(base, model.poses)
            lines.append("\(model.id)：比對 \(a.frames) 幀" + (a.unmatched > 0 ? "，另有 \(a.unmatched) 幀只有一方有骨架" : ""))
            let parts = Self.groups.indices.map { g -> String in
                let d = a.distances[g].sorted()
                guard !d.isEmpty else { return "\(Self.groups[g].name) -" }
                return String(format: "%@ %.1f%% / %.1f%%", Self.groups[g].name,
                              Self.median(d) * 100, d[min(d.count - 1, Int(Double(d.count) * 0.9))] * 100)
            }
            lines.append("    " + parts.joined(separator: "，"))
            lines.append("    左右對調：腳踝 \(a.ankleSwaps) 幀，膝蓋 \(a.kneeSwaps) 幀")
        }
        let thermal = Set(models.flatMap { $0.reports.flatMap { $0.thermal.map(\.state) } }).sorted()
        lines.append("溫度狀態：\(thermal.joined(separator: "、"))")
        return lines.joined(separator: "\n")
    }

    private static func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
