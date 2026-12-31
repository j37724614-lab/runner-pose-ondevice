import CoreMedia
import Foundation
import RunnerPoseKit

/// The 2D of one camera of a long jump, found while it is being filmed. `RunnerPose2DAdapter` takes it once
/// the recording is over, so that only the last second is left to wait for; when something went wrong here
/// it analyses the finished video instead, as without this. Letting go of it stops it.
public final class LiveCameraPoses: Sendable {
    /// The take it is filmed for: the `AnalysisRequest.requestID` that will ask for it.
    public let requestID: UUID

    struct Found: Sendable {
        var poses: [RunnerPose]
        var report: BenchReport
        var rows: [PerFrameRow]
        /// Of the phone's own recording as well, if none is missing in the parts.
        var frameCount: Int
        var frameSize: CGSize
        var regionOfInterest: RunnerRegionOfInterest?
        var detector: DetectorModel
        var partCount: Int
        /// From the last part to the last pose.
        var secondsAfterRecording: Double
    }

    private let video: LiveVideo
    private let work: Task<Found, Error>

    /// Starts at once, on the parts that will come into `folder` (see `LiveVideo`), which is removed at the
    /// end. `calibration` gives the camera's for frames of that size: the request's own is only made when
    /// the video is there.
    public convenience init(
        requestID: UUID,
        partsIn folder: URL,
        fps: Double,
        calibration: @escaping @Sendable (CGSize) throws -> AnalysisCalibration?
    ) {
        let video = LiveVideo(partsIn: folder)
        self.init(requestID: requestID, video: video) {
            let size = try await video.frameSize()
            let region = RunnerPose2DAdapter.regionOfInterest(from: try calibration(size))
            var config = RunnerPose2DAdapter.appConfig()
            config.detectorModel = DetectorModel.forFrames(of: size)
            let engine = try await RunnerPose2DAdapter.engine(for: config)
            let output = try await engine.analyze(
                live: video,
                fps: fps,
                conditions: RunnerPoseEngine.baseConditions(
                    videoName: folder.lastPathComponent, implementationVariant: "runner-analysis-kit-live"
                ),
                regionOfInterest: region
            )
            return Found(
                poses: output.poses, report: output.report, rows: await engine.lastRunPerFrameRows(),
                frameCount: output.frameCount, frameSize: size, regionOfInterest: region, detector: config.detectorModel,
                partCount: video.partCount,
                secondsAfterRecording: video.finishedAt.map { Date().timeIntervalSince($0) } ?? 0
            )
        }
    }

    init(requestID: UUID, video: LiveVideo, _ find: @escaping @Sendable () async throws -> Found) {
        self.requestID = requestID
        self.video = video
        // Below the camera's own work. It rises to the priority of whoever waits for `found`.
        work = Task(priority: .utility) {
            defer { video.remove() }
            return try await find()
        }
    }

    deinit { work.cancel() }

    /// The poses for `camera`, with the times of its finished video. The recording has to be over. Throws
    /// ``Unusable`` when they were made with another start and end line or are not of the same frames.
    func poses(for camera: AnalysisCamera, detector: DetectorModel) async throws -> Found {
        video.recordingIsOver()
        var found = try await withTaskCancellationHandler {
            try await work.value
        } onCancel: {
            work.cancel()
        }
        let recording = try RunnerPose2DAdapter.videoURL(from: camera.video.uri)
        guard found.detector == detector,
              found.regionOfInterest == RunnerPose2DAdapter.regionOfInterest(from: camera.calibration),
              found.frameSize == (try await RunnerPoseEngine.frameSize(of: recording))
        else { throw Unusable.otherSettings }
        let times = try await RunnerPoseEngine.frameTimes(of: recording)
        guard times.count == found.frameCount else {
            throw Unusable.otherFrames(live: found.frameCount, recorded: times.count)
        }
        for index in found.poses.indices { found.poses[index].timestamp = times[found.poses[index].frameIndex] }
        return found
    }

    enum Unusable: Error, Equatable {
        case otherSettings
        case otherFrames(live: Int, recorded: Int)
    }
}
