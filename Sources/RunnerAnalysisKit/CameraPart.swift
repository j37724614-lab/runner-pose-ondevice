import Foundation

/// What the camera stages found, for one camera or for all of a take.
struct CameraStages: Codable, Sendable, Equatable {
    /// The model's own labels, as keypoints_2d.json keeps them.
    var stored2D: Analysis2DResult
    /// The same frames after the leg fix: what every later stage reads.
    var corrected2D: Analysis2DResult
    var pose3D: Analysis3DResult?
}

/// One camera's share of a take, as the phone that filmed it analysed it: a JSON file that travels
/// to the phone that combines the take. It carries everything the joint stages need, so the video
/// stays where it is. Only ``RunnerAnalysisEngine`` writes and reads it; to everything between, it
/// is an opaque file.
struct CameraPart: Codable, Sendable {
    /// Raise it when a reader of the old format would misread the new one.
    static let currentFormat = 1

    var format = CameraPart.currentFormat
    /// Of this camera only, with its calibration as the user clicked it.
    var request: AnalysisRequest
    var stages: CameraStages
    /// The first frames of a long jump's runway video. They tell Server its size and frame times, so
    /// that the numbers need not wait for the whole video. Of the pit, ``LandingPart`` has them.
    var videoStart: VideoExcerpt?

    init(request: AnalysisRequest, stages: CameraStages, videoStart: VideoExcerpt? = nil) {
        self.request = request
        self.stages = stages
        self.videoStart = videoStart
        self.stages.stored2D.overlayVideoURL = nil // a file of this phone
        self.stages.corrected2D.overlayVideoURL = nil
    }

    /// `<directory>/<request ID>-cam<index>.json`, replacing an earlier try's.
    func write(into directory: URL) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let camera = request.cameras[0].cameraIndex
        let url = directory.appendingPathComponent("\(request.requestID.uuidString)-cam\(camera).json")
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
        return url
    }

    static func read(from url: URL) throws -> CameraPart {
        struct Header: Decodable { var format: Int }
        do {
            let data = try Data(contentsOf: url)
            let format = try JSONDecoder().decode(Header.self, from: data).format
            guard format == currentFormat else {
                throw RunnerAnalysisError.invalidRequest(
                    "\(url.lastPathComponent) has part format \(format), this App reads \(currentFormat): "
                        + "update the App on every phone of the room."
                )
            }
            return try JSONDecoder().decode(CameraPart.self, from: data)
        } catch let error as RunnerAnalysisError {
            throw error
        } catch {
            throw RunnerAnalysisError.invalidRequest("\(url.lastPathComponent) is not a camera part: \(error)")
        }
    }

    /// The take the parts make up, as if one phone had run the camera stages of all of them.
    static func joined(
        _ parts: [CameraPart],
        requestID: UUID,
        cameraCount: Int
    ) throws -> (request: AnalysisRequest, stages: CameraStages) {
        let parts = parts.sorted { $0.cameraIndex < $1.cameraIndex }
        guard let first = parts.first, parts.map(\.cameraIndex) == Array(0..<cameraCount) else {
            throw RunnerAnalysisError.invalidRequest(
                "The take has \(cameraCount) cameras, but the parts are of cameras \(parts.map(\.cameraIndex))."
            )
        }
        for part in parts {
            let camera = part.cameraIndex
            guard part.request.requestID == requestID else {
                throw RunnerAnalysisError.invalidRequest("Camera \(camera)'s part is of another take.")
            }
            guard part.settings == first.settings else {
                throw RunnerAnalysisError.invalidRequest(
                    "Camera \(camera) was analysed with other settings than camera 0."
                )
            }
            guard part.models == first.models else {
                throw RunnerAnalysisError.invalidRequest(
                    "Camera \(camera) was analysed with other models than camera 0: "
                        + "update the App on every phone of the room."
                )
            }
        }
        var request = first.request
        request.cameras = parts.flatMap(\.request.cameras)
        return (request, CameraStages(
            stored2D: .joined(parts.map(\.stages.stored2D)),
            corrected2D: .joined(parts.map(\.stages.corrected2D)),
            pose3D: .joined(parts.compactMap(\.stages.pose3D))
        ))
    }

    private var cameraIndex: Int { request.cameras.first?.cameraIndex ?? -1 }

    /// The request without its camera: the same on every phone of a take. Each phone knows only the
    /// lane width its own user typed; the camera stages do not use it, and the take gets camera
    /// 0's, as when one phone has every video.
    private var settings: AnalysisRequest {
        var settings = request
        settings.cameras = []
        settings.kinematicsPolicy.laneWidthM = 0
        return settings
    }

    private var models: [AnalysisModelDescriptor] {
        stages.stored2D.models + (stages.pose3D?.models ?? [])
    }
}

private extension Analysis2DResult {
    /// The cameras' results (at least one) as one. They ran at the same time on different phones:
    /// the duration is the slowest one's.
    static func joined(_ results: [Analysis2DResult]) -> Analysis2DResult {
        var joined = results[0]
        joined.frames = results.flatMap(\.frames)
        joined.durationSeconds = results.map(\.durationSeconds).max() ?? 0
        joined.diagnosticsJSON = joinedDiagnostics(results.compactMap(\.diagnosticsJSON))
        joined.perFrameDiagnosticsCSV = joinedCSV(results.compactMap(\.perFrameDiagnosticsCSV))
        joined.legIdentityKalmanCSV = joinedCSV(results.compactMap(\.legIdentityKalmanCSV))
        joined.reversedCameraIndices = results.reduce(into: []) { $0.formUnion($1.reversedCameraIndices) }
        return joined
    }

    /// `camera_reports` of all cameras, as one phone writes them; what else a phone reports of
    /// itself (`model_setup`) stays per camera, in `phones`.
    private static func joinedDiagnostics(_ documents: [Data]) -> Data? {
        guard documents.count > 1 else { return documents.first }
        var reports: [Any] = []
        var phones: [Any] = []
        for document in documents {
            guard var object = try? JSONSerialization.jsonObject(with: document) as? [String: Any] else { continue }
            reports += object.removeValue(forKey: "camera_reports") as? [Any] ?? []
            phones.append(object)
        }
        return try? JSONSerialization.data(
            withJSONObject: ["camera_reports": reports, "phones": phones],
            options: [.prettyPrinted, .sortedKeys]
        )
    }

    /// One header, then every table's rows. Each table ends with a newline.
    private static func joinedCSV(_ tables: [Data]) -> Data? {
        guard var joined = tables.first else { return nil }
        for table in tables.dropFirst() {
            guard let endOfHeader = table.firstIndex(of: UInt8(ascii: "\n")) else { continue }
            joined.append(table[table.index(after: endOfHeader)...])
        }
        return joined
    }
}

private extension Analysis3DResult {
    /// nil when no phone has the 3D model.
    static func joined(_ results: [Analysis3DResult]) -> Analysis3DResult? {
        guard var joined = results.first else { return nil }
        joined.frames = results.flatMap(\.frames)
        joined.angles = results.flatMap(\.angles)
        joined.durationSeconds = results.map(\.durationSeconds).max() ?? 0
        var seen: Set<String> = []
        joined.warnings = results.flatMap(\.warnings).filter { seen.insert($0).inserted }
        return joined
    }
}
