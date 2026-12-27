import CoreML
import CoreVideo
import Foundation
import RunnerPoseKit

/// One pose model alone on this device: no video, no detector, a constant input predicted over and
/// over, as scripts/pose_models/bench_coreml.swift does on a Mac. Also how Core ML splits the
/// model's operations between the Neural Engine, GPU and CPU (iOS 17.4+).
enum PoseModelTiming {
    struct Result {
        var id: String
        var units: String
        var medianMs: Double
        var p90Ms: Double
        var loadSeconds: Double
        /// "ANE 88, GPU 33" and the operation types off the Neural Engine; nil before iOS 17.4.
        var plan: String?
    }

    static func unitsName(_ units: MLComputeUnits) -> String {
        switch units {
        case .cpuAndNeuralEngine: return "神經網路引擎＋CPU"
        case .all: return "全部"
        case .cpuAndGPU: return "GPU＋CPU"
        case .cpuOnly: return "只用 CPU"
        @unknown default: return "其他"
        }
    }

    /// Loads the bundled model the app would use for `id`, warms it up 20 times, then times `runs`
    /// predictions one after another.
    static func measure(id: String, units: MLComputeUnits, runs: Int) async throws -> Result {
        var config = Config()
        config.poseModelID = id
        guard let source = try RunnerPoseEngine.modelResources(for: config).last?.url else {
            throw NSError(domain: "PoseModelTiming", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "找不到 \(id) 的模型檔"])
        }
        let compiled = try CompiledModelCache.url(for: source)
        let configuration = MLModelConfiguration()
        configuration.computeUnits = units
        let start = Date()
        let model = try MLModel(contentsOf: compiled, configuration: configuration)
        let loadSeconds = Date().timeIntervalSince(start)

        var features: [String: MLFeatureValue] = [:]
        for (name, description) in model.modelDescription.inputDescriptionsByName {
            features[name] = try constantInput(description)
        }
        let input = try MLDictionaryFeatureProvider(dictionary: features)
        for _ in 0..<20 { _ = try model.prediction(from: input) }
        var ms: [Double] = []
        ms.reserveCapacity(runs)
        for _ in 0..<runs {
            let t = DispatchTime.now().uptimeNanoseconds
            _ = try model.prediction(from: input)
            ms.append(Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6)
        }
        ms.sort()

        var plan: String?
        if #available(iOS 17.4, *) {
            plan = try? await devicePlan(compiled, configuration)
        }
        return Result(
            id: id, units: unitsName(units), medianMs: ms[ms.count / 2], p90Ms: ms[ms.count * 9 / 10],
            loadSeconds: loadSeconds, plan: plan
        )
    }

    private static func constantInput(_ d: MLFeatureDescription) throws -> MLFeatureValue {
        switch d.type {
        case .image:
            guard let c = d.imageConstraint else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, c.pixelsWide, c.pixelsHigh, c.pixelFormatType, nil, &buffer)
            guard let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), 128, CVPixelBufferGetDataSize(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            return MLFeatureValue(pixelBuffer: buffer)
        case .multiArray:
            guard let c = d.multiArrayConstraint else { break }
            return MLFeatureValue(multiArray: try MLMultiArray(shape: c.shape, dataType: c.dataType))
        default:
            break
        }
        throw NSError(domain: "PoseModelTiming", code: 2,
                      userInfo: [NSLocalizedDescriptionKey: "不支援的模型輸入 \(d.name)"])
    }

    /// Operations per device Core ML prefers, their share of the estimated cost, and the operation
    /// types that run off the Neural Engine.
    @available(iOS 17.4, *)
    private static func devicePlan(_ compiled: URL, _ configuration: MLModelConfiguration) async throws -> String {
        let plan = try await MLComputePlan.load(contentsOf: compiled, configuration: configuration)
        guard case .program(let program) = plan.modelStructure else { return "不是 ML Program" }
        var counts: [String: Int] = [:]
        var cost: [String: Double] = [:]
        var offANE: [String: Int] = [:]
        for function in program.functions.values {
            for op in function.block.operations {
                guard let usage = plan.deviceUsage(for: op) else { continue }   // constants have none
                let device: String
                switch usage.preferred {
                case .neuralEngine: device = "ANE"
                case .gpu: device = "GPU"
                case .cpu: device = "CPU"
                @unknown default: device = "其他"
                }
                counts[device, default: 0] += 1
                cost[device, default: 0] += plan.estimatedCost(of: op)?.weight ?? 0
                if device != "ANE" { offANE["\(device) \(op.operatorName)", default: 0] += 1 }
            }
        }
        var text = counts.sorted { $0.key < $1.key }
            .map { "\($0.key) \($0.value) 個（估計成本 \(Int(((cost[$0.key] ?? 0) * 100).rounded()))%）" }
            .joined(separator: "，")
        for (key, count) in offANE.sorted(by: { $0.key < $1.key }) {
            text += "\n        \(key) ×\(count)"
        }
        return text
    }
}
