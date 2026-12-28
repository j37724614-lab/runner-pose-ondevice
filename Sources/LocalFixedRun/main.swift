// LocalFixedRun: the whole Local engine on one fixed video with fixed anchors, on the Mac.
//
//     swift run -c release LocalFixedRun --case scripts/fixed_run/cases/37d03be0.json \
//         --video ~/fixed_run/cam1.mp4 --out ~/fixed_run/runs
//
// It builds the request as the iPad app does (the plugin's RunnerPosePlugin.map and the
// frontend's local_analysis_adapter.dart): the file's sha256, its frame rate from the sample
// table, the normalized anchors scaled by the oriented frame size, the 20 m run as start/end
// lines plus the homography points. Then it runs RunnerAnalysisEngine with the app's stages
// (RTMPose Mix B 2D, MotionAGFormer 3D when bundled, speed, gait), writes the same result
// bundle as the iPad, and prints Local's steps next to Server's from the case file.
// scripts/fixed_run/mac_fixed_run.sh runs this and then the backend's Compare on the bundle.

import AVFoundation
import CryptoKit
import Foundation
import RunnerAnalysisKit
import RunnerPoseKit

struct FixedCase: Decodable {
    struct Video: Decodable {
        var fileName: String
        var sha256: String
        var cameraIndex: Int
        var rotationDegrees: Int
    }

    struct Anchors: Decodable {
        var points: [[Double]]
        var leftToMidDistanceM: Double
        var midToRightDistanceM: Double
        var runwayWidthM: Double
    }

    struct Server: Decodable {
        struct Step: Decodable {
            var sourceFrame: Int
            var foot: String
            var contactJoint: String
            var worldXM: Double?
            var stepLengthM: Double?
        }

        var totalTimeS: Double?
        var averageSpeedMps: Double?
        var averageStepLengthM: Double?
        var averageCadenceSpm: Double?
        var steps: [Step]
    }

    var name: String
    var video: Video
    var anchors: Anchors
    var includeOverlays: Bool
    var server: Server
    /// Decoded on its own: AnalysisKinematicsPolicy has its own snake_case keys.
    var kinematicsPolicy = AnalysisKinematicsPolicy()

    enum CodingKeys: String, CodingKey {
        case name, video, anchors, includeOverlays, server
    }

    static func load(_ url: URL) throws -> FixedCase {
        struct Policy: Decodable {
            var kinematicsPolicy: AnalysisKinematicsPolicy
            enum CodingKeys: String, CodingKey { case kinematicsPolicy = "kinematics_policy" }
        }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        var fixed = try decoder.decode(FixedCase.self, from: data)
        fixed.kinematicsPolicy = try JSONDecoder().decode(Policy.self, from: data).kinematicsPolicy
        return fixed
    }
}

struct Options {
    var caseURL: URL
    var videoURL: URL
    var outputURL: URL
    /// The person detector, as `DetectorModel` raw values name them; the app's default otherwise.
    var detector: DetectorModel?
    /// Frames between released by the start/end gate and posed (`Config.maxInFlight`); the app's default otherwise.
    /// 1 is the sequential baseline that pipelined runs are compared against.
    var maxInFlight: Int?
    /// The 2D pose model's spec id; the app's default otherwise.
    var poseModel: String?
    /// Detect every N frames (`Config.detectorCadence`); the app's default otherwise.
    var detectEvery: Int?

    static func parse(_ arguments: [String]) throws -> Options {
        var values: [String: String] = [:]
        var index = 1
        while index < arguments.count {
            let key = arguments[index]
            guard ["--case", "--video", "--out", "--detector", "--max-in-flight", "--pose-model", "--detect-every"].contains(key), index + 1 < arguments.count else {
                throw FixedRunError(usage)
            }
            values[key] = (arguments[index + 1] as NSString).expandingTildeInPath
            index += 2
        }
        guard let caseFile = values["--case"], let video = values["--video"], let out = values["--out"] else {
            throw FixedRunError(usage)
        }
        var detector: DetectorModel?
        if let name = values["--detector"] {
            guard let model = DetectorModel(rawValue: name) else {
                throw FixedRunError("unknown detector \(name); one of \(DetectorModel.allCases.map(\.rawValue))")
            }
            detector = model
        }
        var maxInFlight: Int?
        if let depth = values["--max-in-flight"] {
            guard let value = Int(depth), value >= 1 else {
                throw FixedRunError("--max-in-flight takes a whole number of frames, 1 or more")
            }
            maxInFlight = value
        }
        var detectEvery: Int?
        if let every = values["--detect-every"] {
            guard let value = Int(every), value >= 1 else {
                throw FixedRunError("--detect-every takes a whole number of frames, 1 or more")
            }
            detectEvery = value
        }
        return Options(
            caseURL: URL(fileURLWithPath: caseFile),
            videoURL: URL(fileURLWithPath: video),
            outputURL: URL(fileURLWithPath: out, isDirectory: true),
            detector: detector,
            maxInFlight: maxInFlight,
            poseModel: values["--pose-model"],
            detectEvery: detectEvery
        )
    }
}

let usage = "usage: LocalFixedRun --case CASE.json --video VIDEO.mp4 --out DIR [--detector yolo26l] [--max-in-flight N] [--pose-model ID] [--detect-every N]"

struct FixedRunError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

func sha256(_ url: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
}

/// The request the iPad sends for this case (RunnerPosePlugin.map + mapCalibration).
func request(for fixed: FixedCase, video url: URL) async throws -> AnalysisRequest {
    let digest = try sha256(url)
    guard digest == fixed.video.sha256 else {
        throw FixedRunError("\(url.path) is not the case's video: sha256 \(digest.prefix(16)), case wants \(fixed.video.sha256.prefix(16))")
    }
    let asset = AVURLAsset(url: url)
    guard let track = try await asset.loadTracks(withMediaType: .video).first else {
        throw FixedRunError("\(url.path) has no video track")
    }
    let naturalSize = try await track.load(.naturalSize)
    let transform = try await track.load(.preferredTransform)
    let oriented = CGRect(origin: .zero, size: naturalSize).applying(transform).standardized.size
    let width = Int(oriented.width.rounded()), height = Int(oriented.height.rounded())
    let duration = try await asset.load(.duration).seconds
    let measured = try await VideoFrameRate.measure(url)
    let nominal = Double(try await track.load(.nominalFrameRate))
    let fps = measured?.fps ?? nominal
    let frameCount = measured?.frameCount ?? max(1, Int((duration * fps).rounded()))

    // local_analysis_adapter.dart `_nativeCalibration`, scaled to pixels as the plugin does.
    let anchors = fixed.anchors
    let image = anchors.points.map { AnalysisPoint(x: $0[0] * Double(width), y: $0[1] * Double(height)) }
    let total = anchors.leftToMidDistanceM + anchors.midToRightDistanceM
    var world = [
        AnalysisPoint(x: 0, y: 0), AnalysisPoint(x: total, y: 0),
        AnalysisPoint(x: total, y: anchors.runwayWidthM), AnalysisPoint(x: 0, y: anchors.runwayWidthM),
    ]
    if image.count == 6 {
        world += [
            AnalysisPoint(x: anchors.leftToMidDistanceM, y: 0),
            AnalysisPoint(x: anchors.leftToMidDistanceM, y: anchors.runwayWidthM),
        ]
    }
    let xs = image.map(\.x), ys = image.map(\.y)
    let calibration = AnalysisCalibration(
        startLine: [image[0], image[3]],
        endLine: [image[1], image[2]],
        distanceM: total,
        homographyImagePoints: image,
        homographyWorldPointsM: world,
        roiX: [xs.min()!, xs.max()!],
        roiY: [ys.min()!, ys.max()!]
    )
    return AnalysisRequest(
        analysisKind: .running,
        cameras: [AnalysisCamera(
            cameraIndex: fixed.video.cameraIndex,
            video: AnalysisVideo(
                uri: url.absoluteString, sha256: digest, fps: fps, width: width, height: height,
                frameCount: frameCount, rotationDegrees: fixed.video.rotationDegrees
            ),
            calibration: calibration
        )],
        outputPolicy: AnalysisOutputPolicy(includeOverlays: fixed.includeOverlays),
        kinematicsPolicy: fixed.kinematicsPolicy
    )
}

func format(_ value: Double?, _ digits: Int = 3) -> String {
    value.map { String(format: "%.\(digits)f", $0) } ?? "-"
}

func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : String(repeating: " ", count: width - text.count) + text
}

/// Local's steps and summary from the bundle, next to Server's from the case file.
func report(bundle: URL, fixed: FixedCase) throws {
    func json(_ path: String) throws -> [String: Any] {
        let data = try Data(contentsOf: bundle.appendingPathComponent(path))
        return try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
    }
    let manifest = try json("manifest.json")
    let summary = manifest["summary"] as? [String: Any] ?? [:]
    let steps = (try? json("gait/steps.json"))?["steps"] as? [[String: Any]] ?? []
    let server = fixed.server

    print("\n== stages (s)")
    var total = 0.0
    for stage in manifest["stages"] as? [[String: Any]] ?? [] {
        let seconds = stage["duration_seconds"] as? Double
        total += seconds ?? 0
        print("  \(pad(stage["name"] as? String ?? "?", 10))  \(pad(format(seconds, 2), 7))  \(stage["status"] as? String ?? "")")
    }
    print("  \(pad("total", 10))  \(pad(format(total, 2), 7))")

    print("\n== summary            Local      Server")
    let rows: [(String, Double?, Double?, Int)] = [
        ("steps", Double(steps.count), Double(server.steps.count), 0),
        ("mean step (m)", summary["average_step_length_m"] as? Double, server.averageStepLengthM, 3),
        ("cadence (spm)", summary["average_cadence_spm"] as? Double, server.averageCadenceSpm, 1),
        ("mean speed (m/s)", summary["average_speed_mps"] as? Double, server.averageSpeedMps, 3),
        ("total time (s)", summary["total_time_seconds"] as? Double, server.totalTimeS, 3),
    ]
    for (label, local, theirs, digits) in rows {
        let name = label.padding(toLength: 17, withPad: " ", startingAt: 0)
        print("  \(name) \(pad(format(local, digits), 8))  \(pad(format(theirs, digits), 8))")
    }

    print("\n== steps   Local: frame foot world_x step   |  Server: frame foot world_x step  contact")
    for index in 0..<max(steps.count, server.steps.count) {
        let local = index < steps.count ? steps[index] : nil
        let theirs = index < server.steps.count ? server.steps[index] : nil
        let localText = local.map {
            "\(pad(String($0["source_frame"] as? Int ?? -1), 4)) \(String(($0["foot"] as? String ?? "?").prefix(1))) "
                + "\(pad(format($0["world_x_m"] as? Double), 7)) \(pad(format($0["step_length_m"] as? Double), 5))"
        } ?? pad("-", 24)
        let serverText = theirs.map {
            "\(pad(String($0.sourceFrame), 4)) \(String($0.foot.prefix(1))) \(pad(format($0.worldXM), 7)) "
                + "\(pad(format($0.stepLengthM), 5))  \($0.contactJoint)"
        } ?? "-"
        var flag = ""
        if let local, let theirs {
            let frame = local["source_frame"] as? Int ?? -1
            let foot = local["foot"] as? String ?? ""
            if foot != theirs.foot || abs(frame - theirs.sourceFrame) > 1 { flag = "  <-" }
        } else {
            flag = "  <-"
        }
        print("  \(pad(String(index + 1), 2)) \(localText)   |  \(serverText)\(flag)")
    }
}

do {
    let options = try Options.parse(CommandLine.arguments)
    let fixed = try FixedCase.load(options.caseURL)
    let analysisRequest = try await request(for: fixed, video: options.videoURL)
    let video = analysisRequest.cameras[0].video
    print("case \(fixed.name): \(options.videoURL.lastPathComponent) \(video.width)x\(video.height) "
        + "\(format(video.fps, 3)) fps \(video.frameCount) frames, 3D \(CoreMLMotionAGFormerPredictor.isBundled ? "on" : "OFF (model not bundled)")")

    var poseConfig = RunnerPose2DAdapter.appConfig(for: analysisRequest.analysisKind)
    if let model = options.poseModel { poseConfig.poseModelID = model }
    poseConfig.detectorModel = try await RunnerPose2DAdapter.detector(for: analysisRequest)
    if let detector = options.detector { poseConfig.detectorModel = detector }
    if let depth = options.maxInFlight { poseConfig.maxInFlight = depth }
    if let every = options.detectEvery { poseConfig.detectorCadence = every }
    print("pose model \(poseConfig.poseModelID), detector \(poseConfig.detectorModel.rawValue) "
        + "every \(poseConfig.detectorCadence) frame(s), threshold \(poseConfig.detectorConf), "
        + "frames in flight \(poseConfig.maxInFlight)")
    let engine = RunnerAnalysisEngine(
        pose2D: RunnerPose2DAdapter(config: poseConfig),
        pose3D: CoreMLMotionAGFormerPredictor.isBundled ? OnDemandMotionAGFormer3DProcessor() : nil,
        storage: LocalAnalysisResultStore(rootURL: options.outputURL)
    )
    let started = Date()
    var bundle: URL?
    for await event in await engine.analyze(analysisRequest) {
        guard event.status != .progress else { continue }
        let elapsed = String(format: "%6.2f", Date().timeIntervalSince(started))
        print("[\(elapsed) s] \(event.stage.rawValue) \(event.status.rawValue)\(event.error.map { ": \($0.code) \($0.message)" } ?? "")")
        if event.stage == .completed, let path = event.message { bundle = URL(fileURLWithPath: path, isDirectory: true) }
        if event.stage == .failed { exit(1) }
    }
    guard let bundle else { throw FixedRunError("the engine finished without a result bundle") }
    try report(bundle: bundle, fixed: fixed)
    print("\nbundle: \(bundle.path)")
} catch {
    FileHandle.standardError.write(Data("LocalFixedRun: \(error)\n".utf8))
    exit(2)
}
