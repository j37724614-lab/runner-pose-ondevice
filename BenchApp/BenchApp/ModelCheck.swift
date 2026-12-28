import CoreML
import Foundation
import RunnerPoseKit

/// The app's 2D for long jump (Mix B) and for running (MobileOne-S4, detecting every 2nd frame), each
/// as it is and with one thing changed (`Comparison`), on this device: how long the 2D stage takes, and
/// how far each one's 2D is from its reference on the same frames.
///
/// Uses the speed check's fixed video and start/end lines (Documents/speed_check.mp4 and .json, put
/// there by scripts/fixed_run/ipad_model_check.sh). A case with `"long_jump": true` is analysed as the
/// app does a jump, with either model: without lines, detecting every frame. Every variant gets its own engine.
/// Rounds rotate the order, so warming up over the check favours none. Each variant's 2D is also
/// written as JSON, to draw on a computer.
struct ModelCheck {
    static let launchArgument = "model-check"
    /// The 2D model and how often to detect: a long jump's, and running's.
    private static let settings = [(id: PoseModelCatalog.serverModelID, cadence: 1),
                                   (id: PoseModelCatalog.runningModelID, cadence: 2)]

    /// What the candidate changes. One per launch: Core ML can abort the whole app while it compiles a
    /// model for the GPU (MotionAGFormer on iPad15,3, 2026-12-21), and nothing can catch that.
    enum Comparison: String {
        /// The detector's wide input against its square one.
        case detectorInput = "detector-input"
        /// The pose model on the GPU, against both models on the Neural Engine.
        case poseGPU = "pose-gpu"
        /// The detector on the GPU, against both models on the Neural Engine.
        case detectorGPU = "detector-gpu"

        func apply(to config: inout Config, isCandidate: Bool) {
            config.detectorModel = self == .detectorInput && !isCandidate ? .yolo26l : .yolo26lWide
            guard isCandidate else { return }
            switch self {
            case .detectorInput:
                break
            case .poseGPU:
                config.computeUnits = .cpuAndGPU
                config.detectorComputeUnits = .cpuAndNeuralEngine
            case .detectorGPU:
                config.detectorComputeUnits = .cpuAndGPU
            }
        }

        func label(isCandidate: Bool) -> String {
            switch self {
            case .detectorInput: return isCandidate ? "找人 640×384" : "找人 640×640"
            case .poseGPU: return isCandidate ? "骨架在 GPU" : "都在 ANE"
            case .detectorGPU: return isCandidate ? "找人在 GPU" : "都在 ANE"
            }
        }
    }

    /// What this check needs of the speed check's case file: other videos have no recorded run.
    private struct Case: Decodable {
        var name: String
        /// As `SpeedCheck.Case.anchors`; empty for a long jump.
        var anchors: [[Double]]
        var long_jump: Bool?
    }

    /// Where the video and the case are, and where results go.
    var folder: URL
    var rounds = 3

    var isReady: Bool { SpeedCheck(folder: folder).isReady }

    private struct Variant {
        var id: String
        var cadence: Int
        var isCandidate: Bool
        var label: String
        var engine: RunnerPoseEngine
        var loadSeconds: Double
        /// Where Core ML plans to run each model.
        var chips: String
        var poses: [RunnerPose] = []
        /// One frame at a time, so that neither model waits for the other.
        var alone: BenchReport?
        var reports: [BenchReport] = []
        var name: String {
            "\(id)，" + (cadence == 1 ? "每幀找人" : "每 \(cadence) 幀找人") + "，\(label)"
        }
    }

    /// Runs the check, writes every variant's 2D to `<resultStem>_2d.json` and returns the summary.
    /// `<resultStem>.step` always says what it is doing, for the script to show if the app is aborted.
    func run(
        resultStem: String,
        comparison: Comparison,
        progress showProgress: @escaping @Sendable (String) -> Void
    ) async throws -> String {
        func progress(_ message: String) {
            showProgress(message)
            try? Data(message.utf8).write(to: folder.appendingPathComponent("\(resultStem).step"), options: .atomic)
        }
        let video = folder.appendingPathComponent(SpeedCheck.videoName)
        let fixed = try JSONDecoder().decode(
            Case.self, from: Data(contentsOf: folder.appendingPathComponent(SpeedCheck.caseName))
        )
        let size = try await RunnerPoseEngine.frameSize(of: video)
        let isLongJump = fixed.long_jump == true
        let region = isLongJump ? nil : RunnerRegionOfInterest(points: fixed.anchors.map {
            RunnerRegionPoint(x: $0[0] * size.width, y: $0[1] * size.height)
        })

        var models: [Variant] = []
        // A long jump detects every frame with either model.
        for (id, cadence) in isLongJump ? Self.settings.map({ (id: $0.id, cadence: 1) }) : Self.settings {
            for isCandidate in [false, true] {
                let label = comparison.label(isCandidate: isCandidate)
                progress("載入 \(id)，\(label)")
                var config = Config()
                config.poseModelID = id
                config.detectorCadence = cadence
                comparison.apply(to: &config, isCandidate: isCandidate)
                let clock = ContinuousClock()
                let start = clock.now
                let engine = try await RunnerPoseEngine(config: config)
                await engine.warmUp()
                let loadSeconds = Self.seconds(start.duration(to: clock.now))
                models.append(Variant(
                    id: id, cadence: cadence, isCandidate: isCandidate, label: label, engine: engine,
                    loadSeconds: loadSeconds, chips: try await Self.plannedChips(config)
                ))
            }
        }

        func analyze(_ index: Int, run: Int) async throws -> (poses: [RunnerPose], report: BenchReport) {
            let conditions = RunnerPoseEngine.baseConditions(
                videoName: SpeedCheck.videoName, implementationVariant: "model-check", runIndex: run
            )
            return try await models[index].engine.analyze(
                video, conditions: conditions, regionOfInterest: region,
                runnerSelection: isLongJump ? .wholeTrack : .fromStartLine
            )
        }

        // One untimed run each: the 2D to compare, and the first real frames out of the way.
        for index in models.indices {
            progress("暖機 \(models[index].name)")
            let poses = try await analyze(index, run: 0).poses
            models[index].poses = poses
            progress("單獨計時 \(models[index].name)")
            await models[index].engine.setMaxInFlight(1)
            let alone = try await analyze(index, run: 0).report
            models[index].alone = alone
            await models[index].engine.setMaxInFlight(Config().maxInFlight)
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

    /// The share of each model's work per chip, as Core ML plans it: `computeUnits` only says what it may use.
    private static func plannedChips(_ config: Config) async throws -> String {
        guard #available(iOS 17.4, *) else { return "這個 iOS 版本查不到" }
        let units = [config.detectorComputeUnits ?? config.computeUnits, config.computeUnits]
        var models: [String] = []
        for (resource, units) in zip(try RunnerPoseEngine.modelResources(for: config), units) {
            let configuration = MLModelConfiguration()
            configuration.computeUnits = units
            let plan = try await MLComputePlan.load(
                contentsOf: try CompiledModelCache.url(for: resource.url), configuration: configuration
            )
            guard case .program(let program) = plan.modelStructure, let main = program.functions["main"] else {
                continue
            }
            var share: [String: Double] = [:]
            for operation in main.block.operations {
                guard let device = plan.deviceUsage(for: operation)?.preferred,
                      let cost = plan.estimatedCost(of: operation) else { continue }
                switch device {
                case .cpu: share["CPU", default: 0] += cost.weight
                case .gpu: share["GPU", default: 0] += cost.weight
                case .neuralEngine: share["ANE", default: 0] += cost.weight
                @unknown default: share["其他", default: 0] += cost.weight
                }
            }
            let total = share.values.reduce(0, +)
            let parts = share.sorted { $0.value > $1.value }
                .map { String(format: "%@ %.0f%%", $0.key, $0.value / max(total, .leastNonzeroMagnitude) * 100) }
            models.append(parts.joined(separator: "、"))
        }
        return zip(["找人", "骨架"], models).map { "\($0) \($1)" }.joined(separator: "；")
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
        var variant: String
        var frames: [Frame]
    }

    private func writePoses(of models: [Variant], to url: URL) throws {
        func value(_ v: Double) -> Double? { v.isFinite ? v : nil }
        let dumps = models.map { model in
            PoseDump(model: model.id, cadence: model.cadence, variant: model.label, frames: model.poses.map { pose in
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
            func stage(_ stage: StageTimer.Stage, in reports: [BenchReport]) -> Double {
                Self.median(reports.compactMap { $0.stages[stage.rawValue]?.mean })
            }
            let alone = model.alone.map { [$0] } ?? []
            let wall = model.reports.map(\.totals.wallClockSeconds)
            lines.append(model.name)
            lines.append(String(
                format: "    整段 2D %.2f 秒（%.2f～%.2f）；姿勢模型每次 %.1f 毫秒；找人 %d 次，每次 %.1f 毫秒；載入 %.1f 秒",
                Self.median(wall), wall.min() ?? 0, wall.max() ?? 0, stage(.poseInference, in: model.reports),
                model.reports[0].totals.detectionFrames, stage(.detect, in: model.reports), model.loadSeconds
            ))
            lines.append(String(
                format: "    一次只跑一個模型：姿勢模型每次 %.1f 毫秒，找人每次 %.1f 毫秒",
                stage(.poseInference, in: alone), stage(.detect, in: alone)
            ))
            lines.append("    晶片：\(model.chips)")
        }
        lines += ["", "2D 的差距（距離佔人框高度：中位數 / 90%）"]
        for model in models.dropFirst() {
            // A candidate is held against the reference of the same model; that one against Mix B's.
            guard let base = model.isCandidate
                ? models.first(where: { $0.id == model.id && !$0.isCandidate }) : models.first else { continue }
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
