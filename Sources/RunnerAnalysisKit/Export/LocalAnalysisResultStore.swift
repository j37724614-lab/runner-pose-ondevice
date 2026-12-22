import CryptoKit
import Foundation

public struct LocalAnalysisStoragePolicy: Sendable, Equatable {
    /// Free space that must remain after publishing a bundle.
    public var minimumFreeAfterWriteBytes: Int64
    public var abandonedStagingAge: TimeInterval

    public init(
        minimumFreeAfterWriteBytes: Int64 = 64 * 1024 * 1024,
        abandonedStagingAge: TimeInterval = 24 * 60 * 60
    ) {
        self.minimumFreeAfterWriteBytes = minimumFreeAfterWriteBytes
        self.abandonedStagingAge = abandonedStagingAge
    }
}

public protocol AnalysisStorageCapacityProviding: Sendable {
    func availableCapacity(at url: URL) throws -> Int64?
}

public struct VolumeStorageCapacityProvider: AnalysisStorageCapacityProviding {
    public init() {}

    public func availableCapacity(at url: URL) throws -> Int64? {
        let values = try url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
        ])
        if let importantUsage = values.volumeAvailableCapacityForImportantUsage {
            return importantUsage
        }
        if let available = values.volumeAvailableCapacity {
            return Int64(available)
        }
        return nil
    }
}

/// Writes a result bundle into a hidden staging directory and only publishes it
/// after every artifact, the manifest and its digest have been written.
public actor LocalAnalysisResultStore: AnalysisResultStoring {
    private let rootURL: URL
    private let fileManager: FileManager
    private let policy: LocalAnalysisStoragePolicy
    private let capacityProvider: any AnalysisStorageCapacityProviding

    public init(
        rootURL: URL,
        fileManager: FileManager = .default,
        policy: LocalAnalysisStoragePolicy = LocalAnalysisStoragePolicy(),
        capacityProvider: any AnalysisStorageCapacityProviding = VolumeStorageCapacityProvider()
    ) {
        self.rootURL = rootURL
        self.fileManager = fileManager
        self.policy = policy
        self.capacityProvider = capacityProvider
    }

    public func finalize(
        manifest draft: AnalysisResultManifest,
        pose2D: Analysis2DResult,
        pose3D: Analysis3DResult? = nil,
        kinematics: AnalysisKinematicsResult? = nil,
        gait: AnalysisGaitResult? = nil,
        resourceSampler: AnalysisResourceSampler? = nil
    ) async throws -> StoredAnalysisResult {
        try Task.checkCancellation()
        try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)
        _ = try recoverAbandonedStaging(
            olderThan: Date().addingTimeInterval(-policy.abandonedStagingAge)
        )

        let encoder = Self.encoder()
        let poseData = try encoder.encode(Pose2DArtifactDocument(frames: pose2D.frames))
        let pose3DData = try pose3D.map {
            try encoder.encode(Pose3DArtifactDocument(frames: $0.frames))
        }
        let anglesData = try pose3D.map {
            try encoder.encode(AnalysisAnglesArtifactDocument(frames: $0.angles))
        }
        let kinematicsData = try kinematics.map {
            try encoder.encode(AnalysisKinematicsArtifactDocument(frames: $0.frames))
        }
        let legIdentityData = try gait.map {
            try encoder.encode(AnalysisLegIdentityArtifactDocument(frames: $0.legIdentityFrames))
        }
        let contactsData = try gait.map {
            try encoder.encode(AnalysisContactEventsArtifactDocument(events: $0.contactEvents))
        }
        let stepsData = try gait.map { try encoder.encode($0.steps) }
        let overlayBytes = try pose2D.overlayVideoURL.map { try Self.fileSize(at: $0) } ?? 0
        // Summed from a typed list: one long `+` chain of optionals is too much for the
        // type checker in release builds.
        let writtenCounts: [Int] = [
            poseData.count,
            pose2D.diagnosticsJSON?.count ?? 0,
            pose2D.perFrameDiagnosticsCSV?.count ?? 0,
            pose2D.legIdentityKalmanCSV?.count ?? 0,
            pose3DData?.count ?? 0,
            anglesData?.count ?? 0,
            kinematicsData?.count ?? 0,
            legIdentityData?.count ?? 0,
            contactsData?.count ?? 0,
            stepsData?.count ?? 0,
        ]
        let expectedWriteBytes: Int64 = writtenCounts.reduce(Int64(0)) { $0 + Int64($1) }
            + overlayBytes
            + 1024 * 1024
        if let available = try capacityProvider.availableCapacity(at: rootURL) {
            let required = expectedWriteBytes + policy.minimumFreeAfterWriteBytes
            guard available >= required else {
                throw RunnerAnalysisError.insufficientStorage(
                    requiredBytes: required,
                    availableBytes: available
                )
            }
        }

        let finalURL = rootURL.appendingPathComponent(draft.runID.uuidString, isDirectory: true)
        let stagingURL = rootURL.appendingPathComponent(".\(draft.runID.uuidString).staging", isDirectory: true)
        guard !fileManager.fileExists(atPath: finalURL.path) else {
            throw RunnerAnalysisError.storageFailed("Result bundle already exists: \(finalURL.path)")
        }
        if fileManager.fileExists(atPath: stagingURL.path) {
            try fileManager.removeItem(at: stagingURL)
        }

        do {
            let poseDirectory = stagingURL.appendingPathComponent("pose", isDirectory: true)
            let diagnosticsDirectory = stagingURL.appendingPathComponent("diagnostics", isDirectory: true)
            try fileManager.createDirectory(at: poseDirectory, withIntermediateDirectories: true)
            try fileManager.createDirectory(at: diagnosticsDirectory, withIntermediateDirectories: true)

            let poseURL = poseDirectory.appendingPathComponent("keypoints_2d.json")
            try poseData.write(to: poseURL, options: .atomic)
            let poseCameraIndices = Set(pose2D.frames.map(\.cameraIndex))

            var manifest = draft
            manifest.artifacts.append(Self.artifact(
                type: .pose2d,
                mediaType: "application/json",
                relativePath: "pose/keypoints_2d.json",
                data: poseData,
                cameraIndex: poseCameraIndices.count == 1 ? poseCameraIndices.first : nil
            ))

            if let pose3DData, let anglesData {
                let pose3DURL = poseDirectory.appendingPathComponent("keypoints_3d.json")
                try pose3DData.write(to: pose3DURL, options: .atomic)
                let pose3DCameraIndices = Set(pose3D?.frames.map(\.cameraIndex) ?? [])
                manifest.artifacts.append(Self.artifact(
                    type: .pose3d,
                    mediaType: "application/json",
                    relativePath: "pose/keypoints_3d.json",
                    data: pose3DData,
                    cameraIndex: pose3DCameraIndices.count == 1 ? pose3DCameraIndices.first : nil
                ))

                let anglesURL = stagingURL.appendingPathComponent("angles.json")
                try anglesData.write(to: anglesURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .angles,
                    mediaType: "application/json",
                    relativePath: "angles.json",
                    data: anglesData
                ))
            }

            if let kinematicsData {
                let metricsURL = stagingURL.appendingPathComponent("metrics.json")
                try kinematicsData.write(to: metricsURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .metrics,
                    mediaType: "application/json",
                    relativePath: "metrics.json",
                    data: kinematicsData
                ))
            }

            if let legIdentityData, let contactsData, let stepsData {
                let gaitDirectory = stagingURL.appendingPathComponent("gait", isDirectory: true)
                try fileManager.createDirectory(at: gaitDirectory, withIntermediateDirectories: true)

                let identityURL = gaitDirectory.appendingPathComponent("leg_identity.json")
                try legIdentityData.write(to: identityURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .legIdentity,
                    mediaType: "application/json",
                    relativePath: "gait/leg_identity.json",
                    data: legIdentityData
                ))

                let contactsURL = gaitDirectory.appendingPathComponent("contacts.json")
                try contactsData.write(to: contactsURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .contacts,
                    mediaType: "application/json",
                    relativePath: "gait/contacts.json",
                    data: contactsData
                ))

                let stepsURL = gaitDirectory.appendingPathComponent("steps.json")
                try stepsData.write(to: stepsURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .steps,
                    mediaType: "application/json",
                    relativePath: "gait/steps.json",
                    data: stepsData
                ))
            }

            if let diagnostics = pose2D.diagnosticsJSON {
                let diagnosticsURL = diagnosticsDirectory.appendingPathComponent("runner_pose_bench.json")
                try diagnostics.write(to: diagnosticsURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .diagnostics,
                    mediaType: "application/json",
                    relativePath: "diagnostics/runner_pose_bench.json",
                    data: diagnostics
                ))
            }

            if let perFrameDiagnostics = pose2D.perFrameDiagnosticsCSV {
                let perFrameURL = diagnosticsDirectory.appendingPathComponent("runner_pose_frames.csv")
                try perFrameDiagnostics.write(to: perFrameURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .diagnostics,
                    mediaType: "text/csv",
                    relativePath: "diagnostics/runner_pose_frames.csv",
                    data: perFrameDiagnostics
                ))
            }

            if let legIdentityKalman = pose2D.legIdentityKalmanCSV {
                let reportURL = diagnosticsDirectory.appendingPathComponent("leg_identity_kalman.csv")
                try legIdentityKalman.write(to: reportURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .diagnostics,
                    mediaType: "text/csv",
                    relativePath: "diagnostics/leg_identity_kalman.csv",
                    data: legIdentityKalman
                ))
            }

            if let overlaySource = pose2D.overlayVideoURL {
                let overlayDirectory = stagingURL.appendingPathComponent("overlay", isDirectory: true)
                try fileManager.createDirectory(at: overlayDirectory, withIntermediateDirectories: true)
                let overlayURL = overlayDirectory.appendingPathComponent("main.mp4")
                try fileManager.copyItem(at: overlaySource, to: overlayURL)
                manifest.artifacts.append(try Self.fileArtifact(
                    type: .overlay,
                    mediaType: "video/mp4",
                    relativePath: "overlay/main.mp4",
                    fileURL: overlayURL,
                    cameraIndex: pose2D.frames.first?.cameraIndex
                ))
            }

            if let resourceSampler {
                resourceSampler.stop()
                let resourceTrace = try resourceSampler.jsonData()
                let resourceURL = diagnosticsDirectory.appendingPathComponent("resource_trace.json")
                try resourceTrace.write(to: resourceURL, options: .atomic)
                manifest.artifacts.append(Self.artifact(
                    type: .diagnostics,
                    mediaType: "application/json",
                    relativePath: "diagnostics/resource_trace.json",
                    data: resourceTrace
                ))
            }

            try Task.checkCancellation()
            let manifestData = try encoder.encode(manifest)
            let manifestURL = stagingURL.appendingPathComponent("manifest.json")
            try manifestData.write(to: manifestURL, options: .atomic)
            let manifestDigest = SHA256.hash(data: manifestData)
                .map { String(format: "%02x", $0) }
                .joined()
            try Data("\(manifestDigest)  manifest.json\n".utf8).write(
                to: stagingURL.appendingPathComponent("manifest.sha256"),
                options: .atomic
            )
            try Task.checkCancellation()
            try fileManager.moveItem(at: stagingURL, to: finalURL)
            return StoredAnalysisResult(bundleURL: finalURL, manifest: manifest)
        } catch {
            if fileManager.fileExists(atPath: stagingURL.path) {
                try? fileManager.removeItem(at: stagingURL)
            }
            throw error
        }
    }

    /// Removes incomplete bundles left by an app crash. Only hidden directories
    /// with the exact Step 8 staging suffix and older than the cutoff are touched.
    @discardableResult
    public func recoverAbandonedStaging(olderThan cutoff: Date) throws -> [URL] {
        guard fileManager.fileExists(atPath: rootURL.path) else { return [] }
        let candidates = try fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsSubdirectoryDescendants]
        )
        var removed: [URL] = []
        for candidate in candidates {
            let name = candidate.lastPathComponent
            guard name.hasPrefix("."), name.hasSuffix(".staging") else { continue }
            let values = try candidate.resourceValues(forKeys: [
                .isDirectoryKey, .contentModificationDateKey,
            ])
            guard values.isDirectory == true,
                  let modifiedAt = values.contentModificationDate,
                  modifiedAt < cutoff else { continue }
            try fileManager.removeItem(at: candidate)
            removed.append(candidate)
        }
        return removed.sorted { $0.path < $1.path }
    }

    private static func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return encoder
    }

    private static func artifact(
        type: AnalysisArtifactType,
        mediaType: String,
        relativePath: String,
        data: Data,
        cameraIndex: Int? = nil
    ) -> AnalysisArtifactDescriptor {
        AnalysisArtifactDescriptor(
            type: type,
            mediaType: mediaType,
            relativePath: relativePath,
            sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined(),
            sizeBytes: data.count,
            cameraIndex: cameraIndex
        )
    }

    private static func fileArtifact(
        type: AnalysisArtifactType,
        mediaType: String,
        relativePath: String,
        fileURL: URL,
        cameraIndex: Int? = nil
    ) throws -> AnalysisArtifactDescriptor {
        AnalysisArtifactDescriptor(
            type: type,
            mediaType: mediaType,
            relativePath: relativePath,
            sha256: try fileSHA256(fileURL),
            sizeBytes: Int(try fileSize(at: fileURL)),
            cameraIndex: cameraIndex
        )
    }

    private static func fileSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        return Int64(values.fileSize ?? 0)
    }

    private static func fileSHA256(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

struct Pose2DArtifactDocument: Codable, Equatable {
    var schemaVersion = AnalysisContract.schemaVersion
    var jointOrder = AnalysisCoordinateSystem.wholeBody23JointOrder
    var frames: [Pose2DFrame]

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case jointOrder = "joint_order"
        case frames
    }
}
