import CoreGraphics
import CoreML

/// Which upstream person detector S0 (prescan) and S2 (per-frame gate) use.
/// They always share **one** instance of whichever is chosen (規劃書 §03 / §04).
///
/// `yolo26{n,s,m,l,x}` load from `yolo26<scale>.mlpackage` (ultralytics/yolo-ios-app
/// v8.3.0 release: COCO detect, INT8, 640, end2end NMS-free). `yolo26x` is the
/// high-accuracy benchmark candidate but is heavy on ANE. `visionHuman` uses
/// `VNDetectHumanRectanglesRequest` (free, no AGPL) — optional comparison.
public enum DetectorModel: String, CaseIterable, Sendable {
    case yolo26n, yolo26s, yolo26m, yolo26l, yolo26x
    /// YOLO26-L at a 1280 input, as Server detects (Server runs X at 1280); not bundled by
    /// default. scripts/detector/export_yolo26_coreml.py writes it.
    case yolo26l1280 = "yolo26l_1280"
    /// YOLO26-L at 640 x 384. A 16:9 frame is as large in it as in the 640 x 640 one, which pads it
    /// to a square: the same boxes for 40 % less work. The same export script writes it.
    case yolo26lWide = "yolo26l_640x384"
    case visionHuman

    /// Resource basename for the `.mlpackage` (nil for `visionHuman`).
    var mlpackageName: String? {
        switch self {
        case .visionHuman: return nil
        default: return rawValue
        }
    }

    /// The detector for frames of `size`: the wide input shrinks people in frames narrower than it.
    public static func forFrames(of size: CGSize) -> DetectorModel {
        size.width * 384 >= size.height * 640 ? .yolo26lWide : .yolo26l
    }
}

public struct PipelineProgress: Sendable {
    public enum Stage: String, Sendable {
        case initializing
        case warmingUp
        case prescan
        case processing
        case finished
    }

    public var stage: Stage
    public var currentFrame: Int
    public var totalFrames: Int
    public var message: String

    public init(stage: Stage, currentFrame: Int = 0, totalFrames: Int = 0, message: String = "") {
        self.stage = stage
        self.currentFrame = currentFrame
        self.totalFrames = totalFrames
        self.message = message
    }
}

/// How the runner is told from the other people in the video.
public enum RunnerSelection: String, Sendable {
    /// While reading: whoever is nearest the start line, or without lines the tallest person, from
    /// there to the end line.
    case fromStartLine
    /// After tracking everyone through the whole video (`RunnerTrackChoice`), and then on every frame
    /// where they are tracked, past the end line too. Reads the video twice.
    case wholeTrack
}

/// All runtime knobs. Defaults reproduce the desktop `prescan_filter_valid_video.py`
/// behaviour; the final `detectorModel` / `detectorCadence` are picked after the
/// §08 先導 sweep in BenchApp.
public struct Config: Sendable {
    // ---- Core ML ----
    public var computeUnits: MLComputeUnits = .cpuAndNeuralEngine
    /// The detector's own processing units, to put the two models on different chips; nil: `computeUnits`.
    public var detectorComputeUnits: MLComputeUnits?
    public var poseModelID: String = PoseModelCatalog.defaultModelID

    // ---- detector (S0 + S2) ----
    public var detectorModel: DetectorModel = .yolo26l
    /// Detector inference input long-edge (YOLO26 native is 640). (規劃書 §04)
    public var detectorImageSize: Int = 640
    /// Confidence threshold for a box to "qualify", in prescan and tracking: Server's 0.25
    /// (runner-analysis-pipeline core/tracking `PRESCAN_CONF` and pass1's `conf=0.25`).
    /// 0.45 dropped the runner where a 640 input left them small: session 37d03be0 frame 86
    /// scored 0.47 in PyTorch and missed on the device, and Server tracked it.
    public var detectorConf: Double = 0.25
    /// NMS IoU — matches prescan `--iou`.
    public var detectorIoU: Double = 0.7
    /// Minimum box height in **source pixels** to qualify — matches prescan `--min-height`.
    /// TODO(confirm): copy the production backend value (規劃書 §12 待你確認).
    public var minBoxHeight: Double = 40

    // ---- S0 prescan (ported from prescan_filter_valid_video.py) ----
    public var prescanStride: Int = 15
    public var prescanBufferSec: Double = 0.5
    public var prescanMaxGapSec: Double = 1.0
    /// Decode only sampled frames during prescan (`cap.grab()` equivalent).
    public var prescanUseGrab: Bool = true

    // ---- S2 detection cadence ----
    /// Once the runner is locked past the start line, detect every N frames. The frames between
    /// wait for the next detection and get a box between the two (`BBoxTracker`); if that detection
    /// does not find the same runner they are detected after all. Every frame is posed. 1 detects
    /// every frame.
    public var detectorCadence: Int = 1
    /// Never go longer than this many frames without a detection.
    public var trackerStalenessLimit: Int = 12
    /// Treat a fresh detection as the same runner when it overlaps the tracked box by at least this much.
    public var trackerMinIoU: Double = 0.05
    /// Fallback matching radius as a fraction of the source-frame diagonal when IoU is too low.
    public var trackerMaxCenterDistanceRatio: Double = 0.25
    /// Weight of the current detector-box centre in the HRNet crop EMA.
    public var poseCropCenterAlpha: Double = 0.70
    /// Per-frame decay applied when the HRNet detector box becomes smaller.
    public var poseCropShrinkRetention: Double = 0.90
    /// HRNet padding after temporal stabilization and aspect correction.
    public var poseCropSafetyScale: Double = 1.25
    /// Calibration track corridor in oriented source-video pixel coordinates.
    /// Matches Server projection semantics, including start/end roll margins.
    public var regionOfInterest: RunnerRegionOfInterest?
    public var runnerSelection: RunnerSelection = .fromStartLine

    // ---- concurrency / memory ----
    /// Frames between released by the start/end gate and posed: the frame loop reads, detects and
    /// crops ahead while the pose worker runs the model (規劃書 §04 管線並行). 1 is the sequential
    /// baseline (every pose before the next frame); outputs are the same at any depth. Each extra
    /// frame holds one model-sized crop. On iPad (3) the 2D stage took 1.69 s at 3 and 2.44 s at 1
    /// (2026-12-27, scripts/fixed_run/ipad_speed_check.sh).
    public var maxInFlight: Int = 3

    // ---- thermal ----
    /// Under `.serious` thermal state, stretch `detectorCadence` and drop processing rate.
    public var adaptiveThermal: Bool = true

    // ---- debug / progress ----
    public var progressHandler: (@Sendable (PipelineProgress) -> Void)?

    // ---- postprocess ----
    /// Fast path for device-side benchmarking. Full DarkPose is accurate but expensive in
    /// pure Swift; the fast path uses argmax + local quarter-pixel refinement.
    public var fastHeatmapDecode: Bool = true

    // ---- HRNet model contract (fixed; do not change) ----
    /// Core ML input image size, width × height (規劃書 §02 模型契約).
    public let hrnetInputWidth = 288
    public let hrnetInputHeight = 384
    /// Heatmap size, width × height.
    public let heatmapWidth = 72
    public let heatmapHeight = 96
    /// DarkPose Gaussian modulation kernel (odd). MMPose config: 11.
    public let darkPoseKernel = 11

    public init() {}
}
