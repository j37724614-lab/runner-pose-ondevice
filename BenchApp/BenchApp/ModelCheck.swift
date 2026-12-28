import Foundation
import RunnerPoseKit

/// Mix B and MobileOne-S4, detecting every frame or every 2nd, on this device: how long the 2D
/// stage takes, and how far each one's 2D is from its reference on the same frames.
///
/// Uses the speed check's fixed video and start/end lines (Documents/speed_check.mp4 and .json, put
/// there by scripts/fixed_run/ipad_model_check.sh). Every pose model gets its own engine with the
/// same detector and settings. Rounds rotate the order, so warming up over the check favours none.
/// Each variant's 2D is also written as JSON, to draw on a computer.
struct ModelCheck {
    static let launchArgument = "model-check"
    static let baseline = PoseModelCatalog.serverModelID
    static let candidates = [PoseModelCatalog.runningModelID]
    static let cadences = [1, 2]

    /// What this check needs of the speed check's case file: other videos have no recorded run.
    private struct Case: Decodable {
        var name: String
        /// As `SpeedCheck.Case.anchors`.
        var anchors: [[Double]]
    }

    /// Where the video and the case are, and where results go.
    var folder: URL
    var rounds = 3

    var isReady: Bool { SpeedCheck(folder: folder).isReady }

    private struct Variant {
        var id: String
        var cadence: Int
        var engine: RunnerPoseEngine
        var loadSeconds: Double
        var poses: [RunnerPose] = []
        var reports: [BenchReport] = []
        var name: String { "\(id)，" + (cadence == 1 ? "每幀找人" : "每 \(cadence) 幀找人") }
    }

    /// Runs the check, writes every variant's 2D to `<resultStem>_2d.json` and returns the summary.
    func run(resultStem: String, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let video = folder.appendingPathComponent(SpeedCheck.videoName)
        let fixed = try JSONDecoder().decode(
            Case.self, from: Data(contentsOf: folder.appendingPathComponent(SpeedCheck.caseName))
        )
        let size = try await RunnerPoseEngine.frameSize(of: video)
        let region = RunnerRegionOfInterest(points: fixed.anchors.map {
            RunnerRegionPoint(x: $0[0] * size.width, y: $0[1] * size.height)
        })

        let ids = [Self.baseline] + Self.candidates
        var models: [Variant] = []
        for id in ids {
            progress("載入 \(id)")
            var config = Config()
            config.poseModelID = id
            let clock = ContinuousClock()
            let start = clock.now
            let engine = try await RunnerPoseEngine(config: config)
            await engine.warmUp()
            let loadSeconds = Self.seconds(start.duration(to: clock.now))
            models += Self.cadences.map { Variant(id: id, cadence: $0, engine: engine, loadSeconds: loadSeconds) }
        }

        func analyze(_ index: Int, run: Int) async throws -> (poses: [RunnerPose], report: BenchReport) {
            let conditions = RunnerPoseEngine.baseConditions(
                videoName: SpeedCheck.videoName, implementationVariant: "model-check", runIndex: run
            )
            await models[index].engine.setDetectorCadence(models[index].cadence)
            return try await models[index].engine.analyze(video, conditions: conditions, regionOfInterest: region)
        }

        // One untimed run each: the 2D to compare, and the first real frames out of the way.
        for index in models.indices {
            progress("暖機 \(models[index].name)")
            let poses = try await analyze(index, run: 0).poses
            models[index].poses = poses
        }
        for round in 0..<rounds {
            for step in models.indices {
                try Task.checkCancellation()
                let index = (step + round) % models.count
                progress("第 \(round + 1) / \(rounds) 輪：\(models[index].name)")
                let report = try await analyze(index, run: round + 1).report
                models[index].reports.append(report)
            }
        }

        try writePoses(of: models, to: folder.appendingPathComponent("\(resultStem)_2d.json"))
        return summary(of: models, fixed: fixed)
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
        /// Per group: distances to the reference's joints, as a share of its box height.
        var distances: [[Double]] = Array(repeating: [], count: ModelCheck.groups.count)
        /// Frames whose left and right ankles (knees) are clearly the other way round from the reference's.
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
        var cadence: Int
        var frames: [Frame]
    }

    private func writePoses(of models: [Variant], to url: URL) throws {
        func value(_ v: Double) -> Double? { v.isFinite ? v : nil }
        let dumps = models.map { model in
            PoseDump(model: model.id, cadence: model.cadence, frames: model.poses.map { pose in
                PoseDump.Frame(
                    frame: pose.frameIndex,
                    box: pose.bbox.map { [$0.x1, $0.y1, $0.x2, $0.y2] },
                    joints: pose.joints.map { [value($0.x), value($0.y), value($0.score)] }
                )
            })
        }
        try JSONEncoder().encode(dumps).write(to: url, options: .atomic)
    }

    private func summary(of models: [Variant], fixed: Case) -> String {
        guard let first = models.first?.reports.first else { return "停止：沒有跑完任何一次" }
        var lines = [
            "模型比較 \(fixed.name)，\(first.conditions.deviceModel)，iOS \(first.conditions.osVersion)，"
                + "\(first.conditions.appBuild)，每種 \(rounds) 次",
            "",
            "速度（中位數）",
        ]
        for model in models {
            func stage(_ stage: StageTimer.Stage) -> Double {
                Self.median(model.reports.compactMap { $0.stages[stage.rawValue]?.mean })
            }
            let wall = model.reports.map(\.totals.wallClockSeconds)
            lines.append(model.name)
            lines.append(String(
                format: "    整段 2D %.2f 秒（%.2f～%.2f）；姿勢模型每次 %.1f 毫秒；找人 %d 次，每次 %.1f 毫秒；載入 %.1f 秒",
                Self.median(wall), wall.min() ?? 0, wall.max() ?? 0, stage(.poseInference),
                model.reports[0].totals.detectionFrames, stage(.detect), model.loadSeconds
            ))
        }
        lines += ["", "2D 的差距（距離佔人框高度：中位數 / 90%）"]
        for model in models.dropFirst() {
            // Detecting less often is held against the same model; another model against Mix B.
            guard let base = model.cadence == 1 ? models.first
                : models.first(where: { $0.id == model.id && $0.cadence == 1 }) else { continue }
            let a = Self.agreement(base.poses, model.poses)
            lines.append("\(model.name)，和「\(base.name)」比：\(a.frames) 幀" + (a.unmatched > 0 ? "，另有 \(a.unmatched) 幀只有一方有骨架" : ""))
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
