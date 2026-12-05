import Foundation

/// Resolves the bundled pose contracts and their matching estimators and decoders.
///
public enum PoseModelCatalog {
    /// Standalone 2D API and BenchApp baseline.
    public static let defaultModelID = "hrnet_w48_wholebody23"
    /// The 2D checkpoint selected by the Server upload workflow.
    public static let serverModelID = "rtmpose_l_halpe26_mixb"
    static let directory = "PoseModels"

    /// Prefer the server checkpoint when it was staged for this build. Existing
    /// HRNet-only installations continue to load the baseline model.
    public static var bundledLocalModelID: String {
        guard let spec = try? runnableSpec(named: serverModelID),
              let features = spec.coreml,
              ModelResources.exists(features.resourceName) else {
            return defaultModelID
        }
        return serverModelID
    }

    /// Every valid bundled spec.
    public static func all() throws -> [PoseModelSpec] {
        try specURLs().map { try PoseModelSpec.load(from: $0) }
    }

    /// The bundled spec whose id or alias is `name`.
    public static func spec(named name: String) throws -> PoseModelSpec {
        let specs = try all()
        if let spec = specs.first(where: { $0.names.contains(name) }) {
            return spec
        }
        throw PoseModelSpecError.notFound(name, available: specs.flatMap(\.names))
    }

    /// A spec the phone can run: not a template, and with a Core ML section.
    public static func runnableSpec(named name: String) throws -> PoseModelSpec {
        let spec = try spec(named: name)
        guard spec.status != .template, spec.coreml != nil else {
            throw PoseModelSpecError.notRunnableOnDevice(spec.id)
        }
        return spec
    }

    static func makeEstimator(for spec: PoseModelSpec, config: Config) throws -> any PoseEstimator {
        try spec.require(JointName.allCases, for: "RunnerPoseKit's WholeBody23 output")
        if spec.id == HRNetRunner.modelID {
            return try HRNetRunner(config: config)
        }
        guard spec.output.kind == .simcc else {
            throw PoseModelSpecError.notRunnableOnDevice(spec.id)
        }
        return try CoreMLSimCCPoseEstimator(spec: spec, computeUnits: config.computeUnits)
    }

    /// The decoder for a spec's `decoder` field.
    static func decoder(for spec: PoseModelSpec, config: Config) throws -> any KeypointDecoder {
        switch spec.decoder {
        case .darkHeatmap:
            return HeatmapDecoder(config: config)
        case .simccArgmax:
            return try SimCCKeypointDecoder(spec: spec)
        case .argmaxHeatmap:
            // TODO(mac): plain argmax heatmap decoding (no DarkPose refinement) if a model needs it.
            throw PoseModelSpecError.invalid(id: spec.id, "argmax_heatmap decoder is not implemented on device yet")
        }
    }

    private static func specURLs() -> [URL] {
        var seen = Set<String>()
        return ModelResources.candidateBundles.flatMap { bundle in
            let nested = (bundle.urls(forResourcesWithExtension: "json", subdirectory: directory) ?? [])
                .map { $0 as URL }
            // CocoaPods may copy individually matched JSON files to the bundle root.
            let flat = [defaultModelID, serverModelID].compactMap {
                bundle.url(forResource: $0, withExtension: "json")
            }
            return nested + flat
        }.filter {
            seen.insert($0.lastPathComponent).inserted
        }
    }
}
