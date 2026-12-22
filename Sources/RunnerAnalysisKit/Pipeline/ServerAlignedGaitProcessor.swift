import Foundation

public struct AnalysisGaitResult: Sendable, Equatable {
    public var legIdentityFrames: [AnalysisLegIdentityFrame]
    public var contactEvents: [AnalysisContactEvent]
    public var steps: AnalysisStepsArtifactDocument
    public var durationSeconds: Double
    public var warnings: [String]

    public init(
        legIdentityFrames: [AnalysisLegIdentityFrame],
        contactEvents: [AnalysisContactEvent],
        steps: AnalysisStepsArtifactDocument,
        durationSeconds: Double,
        warnings: [String] = []
    ) {
        self.legIdentityFrames = legIdentityFrames
        self.contactEvents = contactEvents
        self.steps = steps
        self.durationSeconds = durationSeconds
        self.warnings = warnings
    }
}

/// Local's gait stage: Server's step analysis (ServerStepAnalysis) on the inputs Server gives it,
/// with Local's toe-off and contact time added to each step.
///
/// Server's inputs, as runner-analysis-pipeline builds them for a run:
/// - ankle rows from the cleaned H36M17 stream in Server's runner crop, put back in image pixels
///   (ServerPose2DStream, the stream MotionAGFormer lifts);
/// - heel and big toe as the 2D model gave them, after the leg identity fix;
/// - each camera as the backend configures it: a calibration with homography points carries no
///   distance, so Server measures with the homography and not the start/end lines
///   (running-analysis-backend utils/pipeline_config.py `camera_config_from_homography_anchors`).
public struct ServerAlignedGaitProcessor: AnalysisGaitProcessing {
    public init() {}

    public func process(
        pose2D: Analysis2DResult,
        kinematics: AnalysisKinematicsResult?,
        request: AnalysisRequest
    ) throws -> AnalysisGaitResult {
        let startedAt = Date()
        var identity: [AnalysisLegIdentityFrame] = []
        var input = Self.StepInput()
        var cameraFrames: [Int: CameraFrames] = [:]

        let cameras = request.cameras.sorted { $0.cameraIndex < $1.cameraIndex }
        for (position, camera) in cameras.enumerated() {
            input.cameras.append(Self.serverCamera(camera.calibration))
            input.fps.append(camera.video.fps)
            let frames = pose2D.frames
                .filter {
                    $0.cameraIndex == camera.cameraIndex && $0.valid
                        && $0.joints.count == AnalysisCoordinateSystem.wholeBody23JointOrder.count
                }
                .sorted { $0.sourceFrame < $1.sourceFrame }
            guard frames.count >= 5 else { continue }
            let corrected = Self.correctLegIdentity(frames, swapEnabled: pose2D.legIdentityDPEnabled)
            identity.append(contentsOf: corrected.identity)
            guard let stream = ServerPose2DStream.camera(
                corrected.frames, imageWidth: camera.video.width, imageHeight: camera.video.height
            ) else { continue }
            cameraFrames[position] = CameraFrames(
                frames: corrected.frames,
                firstSeqFrame: input.rows.count,
                fps: camera.video.fps > 0 ? camera.video.fps : ServerStepAnalysis.defaultFPS
            )
            input.append(stream, cam: position, fps: camera.video.fps)
        }

        let result = ServerStepAnalysis.analyze(
            rows: input.rows, footContacts: input.footContacts, cameras: input.cameras,
            distanceM: nil, fps: input.fps
        )
        var contacts: [AnalysisContactEvent] = []
        var steps: [AnalysisStepSample] = []
        for (index, event) in result.events.enumerated() {
            guard let camera = cameraFrames[event.cam] else { continue }
            let frameIndex = event.seqFrame - camera.firstSeqFrame
            let frame = camera.frames[frameIndex]
            let cameraIndex = cameras[event.cam].cameraIndex
            let foot: AnalysisFoot = event.foot == .left ? .left : .right
            let joint = Self.contactJoint(event.contactJoint)
            let confidence = event.contactConf.isNaN ? 0 : Self.clamp01(event.contactConf)
            let world = event.worldX.flatMap { x in event.worldY.map { AnalysisPoint(x: x, y: $0) } }
            contacts.append(AnalysisContactEvent(
                eventIndex: 0,
                eventType: joint == .heel ? .heelStrike : joint == .bigToe ? .toeStrike : .touchdown,
                foot: foot,
                cameraIndex: cameraIndex,
                sourceFrame: frame.sourceFrame,
                timestampSeconds: frame.timestampSeconds,
                contactJoint: joint,
                imagePoint: AnalysisPoint(x: event.contactX, y: event.contactY),
                worldPointM: world,
                confidence: confidence,
                reason: event.contactSelectionReason
            ))

            let next = result.events.dropFirst(index + 1).first { $0.cam == event.cam }
            let stop = next.map { $0.seqFrame - camera.firstSeqFrame }
                ?? min(camera.frames.count - 1, frameIndex + Int(camera.fps * 0.30))
            var contactTime: Double?
            if let toeOff = camera.toeOff(after: frameIndex, foot: foot, stop: stop) {
                let toeFrame = camera.frames[toeOff.frameIndex]
                contactTime = max(0, toeFrame.timestampSeconds - frame.timestampSeconds)
                contacts.append(AnalysisContactEvent(
                    eventIndex: 0,
                    eventType: .toeOff,
                    foot: foot,
                    cameraIndex: cameraIndex,
                    sourceFrame: toeFrame.sourceFrame,
                    timestampSeconds: toeFrame.timestampSeconds,
                    contactJoint: toeOff.joint,
                    imagePoint: toeOff.point,
                    confidence: Self.clamp01(toeOff.confidence),
                    reason: "same_foot_vertical_departure"
                ))
            }

            let previous = steps.last
            steps.append(AnalysisStepSample(
                stepIndex: steps.count + 1,
                eventType: .step,
                foot: foot,
                cameraIndex: cameraIndex,
                sourceFrame: frame.sourceFrame,
                timestampSeconds: frame.timestampSeconds,
                worldXM: event.worldX,
                worldYM: event.worldY,
                stepLengthM: event.stepLengthM,
                // Server reports steps only; a stride is this step and the one before it.
                strideLengthM: event.stepLengthM.flatMap { step in previous?.stepLengthM.map { step + $0 } },
                contactTimeSeconds: contactTime,
                speedMPS: Self.nearestSpeed(cameraIndex: cameraIndex, sourceFrame: frame.sourceFrame, kinematics: kinematics),
                confidence: confidence
            ))
        }
        contacts.sort {
            if $0.sourceFrame == $1.sourceFrame { return $0.eventType.rawValue < $1.eventType.rawValue }
            return $0.sourceFrame < $1.sourceFrame
        }
        for index in contacts.indices { contacts[index].eventIndex = index }

        var warnings: [String] = []
        if steps.isEmpty {
            warnings.append("No reliable Local touchdown peaks were detected.")
        }
        if !result.rejected.isEmpty {
            warnings.append("\(result.rejected.count) touchdown(s) had no valid contact point and were left out, as on Server.")
        }
        if !steps.isEmpty && steps.allSatisfy({ $0.stepLengthM == nil }) {
            warnings.append("Step timing was detected, but step length needs valid camera calibration.")
        }
        return AnalysisGaitResult(
            legIdentityFrames: identity,
            contactEvents: contacts,
            steps: AnalysisStepsArtifactDocument(
                averageStepLengthM: result.averageStepLengthM,
                averageStrideLengthM: Self.mean(steps.compactMap(\.strideLengthM)),
                averageCadenceSPM: result.averageCadenceSPM,
                steps: steps
            ),
            durationSeconds: Date().timeIntervalSince(startedAt),
            warnings: warnings
        )
    }
}

extension ServerAlignedGaitProcessor {
    /// The tracked stream as Server's step analysis reads it.
    struct StepInput {
        var rows: [ServerStepAnalysis.AnkleRow] = []
        var footContacts: [Int: ServerStepAnalysis.FootContacts] = [:]
        var cameras: [ServerStepAnalysis.Camera] = []
        var fps: [Double] = []
        private var seqTime = 0.0

        /// records.py `load_ankle_positions` and `load_foot_contact_positions` for one camera.
        mutating func append(_ stream: ServerPose2DStream.CameraStream, cam: Int, fps: Double) {
            for index in stream.source.indices {
                let frame = stream.source[index]
                let seq = rows.count
                func ankle(_ joint: Int) -> ServerStepAnalysis.Point {
                    let point = stream.imagePoint(frame: index, joint: joint)
                    return .init(x: point.x, y: point.y, conf: point.score)
                }
                rows.append(ServerStepAnalysis.AnkleRow(
                    seqFrame: seq,
                    origFrame: frame.sourceFrame,
                    timeS: fps > 0 ? Double(frame.sourceFrame) / fps : Double(seq) / 60,
                    seqTimeS: seqTime,
                    cam: cam,
                    left: ankle(ServerPose2DStream.leftAnkle),
                    right: ankle(ServerPose2DStream.rightAnkle)
                ))
                seqTime += 1 / ServerStepAnalysis.fpsFor(self.fps, cam)
                func point(_ joint: Int) -> ServerStepAnalysis.Point {
                    let value = frame.joints[joint]
                    return .init(x: value.x, y: value.y, conf: value.score)
                }
                footContacts[seq] = [
                    .left: [.heel: point(JointIndex.leftHeel), .bigToe: point(JointIndex.leftBigToe)],
                    .right: [.heel: point(JointIndex.rightHeel), .bigToe: point(JointIndex.rightBigToe)],
                ]
            }
        }
    }

    /// Server's camera config for a Local calibration (see the type's notes).
    static func serverCamera(_ calibration: AnalysisCalibration?) -> ServerStepAnalysis.Camera {
        guard let calibration else { return ServerStepAnalysis.Camera() }
        let image = calibration.homographyImagePoints ?? []
        let world = calibration.homographyWorldPointsM ?? []
        let homography = !image.isEmpty && image.count == world.count
        return ServerStepAnalysis.Camera(
            homographySource: homography ? image : nil,
            homographyWorld: homography ? world : nil,
            startLine: calibration.startLine,
            endLine: calibration.endLine,
            distanceM: homography ? nil : calibration.distanceM
        )
    }

    static func contactJoint(_ name: String) -> AnalysisContactJoint {
        if name.hasSuffix("_heel") { return .heel }
        if name.hasSuffix("_big_toe") { return .bigToe }
        if name.hasSuffix("_ankle") { return .ankle }
        return .unknown
    }

    /// One camera's frames with Local's own six-Hz foot trajectories, for toe-off.
    struct CameraFrames {
        var frames: [Pose2DFrame]
        var firstSeqFrame: Int
        var fps: Double
        private var trajectories: [Int: Trajectory]
        private var departure: Double

        init(frames: [Pose2DFrame], firstSeqFrame: Int, fps: Double) {
            self.frames = frames
            self.firstSeqFrame = firstSeqFrame
            self.fps = fps
            var trajectories: [Int: Trajectory] = [:]
            for joint in [JointIndex.leftAnkle, JointIndex.rightAnkle, JointIndex.leftBigToe, JointIndex.rightBigToe] {
                trajectories[joint] = ServerAlignedGaitProcessor.trajectory(frames, joint: joint, fps: fps)
            }
            self.trajectories = trajectories
            let lower = zip(trajectories[JointIndex.leftAnkle]!.rawY, trajectories[JointIndex.rightAnkle]!.rawY).map { max($0, $1) }
            let smooth = ButterworthLowPass.touchdownSignal(lower, fps: fps)
            let iqr = ServerStepAnalysis.percentile(smooth, 75) - ServerStepAnalysis.percentile(smooth, 25)
            departure = max(2, max(iqr * 0.20, 1.5) * 0.5)
        }

        /// The first frame after a touchdown where that foot's ankle has clearly left the ground,
        /// with its big toe (or ankle) point.
        func toeOff(after touchdown: Int, foot: AnalysisFoot, stop: Int)
            -> (frameIndex: Int, joint: AnalysisContactJoint, point: AnalysisPoint, confidence: Double)? {
            let ankleIndex = foot == .left ? JointIndex.leftAnkle : JointIndex.rightAnkle
            let toeIndex = foot == .left ? JointIndex.leftBigToe : JointIndex.rightBigToe
            guard let values = trajectories[ankleIndex]?.smoothY, touchdown < values.count else { return nil }
            let start = min(values.count - 1, touchdown + max(2, Int(fps * 0.04)))
            let upper = min(values.count - 1, stop)
            guard start < upper else { return nil }
            let groundY = values[touchdown]
            guard let index = (start..<upper).first(where: {
                values[$0] <= groundY - departure && values[min($0 + 1, values.count - 1)] <= groundY - departure
            }) else { return nil }
            let toe = frames[index].joints[toeIndex]
            let useToe = toe.score >= 0.50
            let joint = useToe ? toeIndex : ankleIndex
            let point = ServerAlignedGaitProcessor.smoothedPoint(
                joint: joint, frameIndex: index, fallback: frames[index].joints[joint], trajectories: trajectories
            )
            return (index, useToe ? .bigToe : .ankle, point, frames[index].joints[joint].score)
        }
    }

    enum JointIndex {
        static let leftHip = 11, rightHip = 12
        static let leftKnee = 13, rightKnee = 14
        static let leftAnkle = 15, rightAnkle = 16
        static let leftBigToe = 17, leftSmallToe = 18, leftHeel = 19
        static let rightBigToe = 20, rightSmallToe = 21, rightHeel = 22
        static let sidePairs = [
            (leftHip, rightHip), (leftKnee, rightKnee), (leftAnkle, rightAnkle),
            (leftBigToe, rightBigToe), (leftSmallToe, rightSmallToe),
            (leftHeel, rightHeel),
        ]
    }

    struct CorrectedFrames {
        var frames: [Pose2DFrame]
        var identity: [AnalysisLegIdentityFrame]
    }

    struct Trajectory {
        var rawX: [Double]
        var rawY: [Double]
        var smoothX: [Double]
        var smoothY: [Double]
        var score: [Double]
    }

    static func correctLegIdentity(_ frames: [Pose2DFrame], swapEnabled: Bool) -> CorrectedFrames {
        var corrected: [Pose2DFrame] = []
        var identity: [AnalysisLegIdentityFrame] = []
        corrected.reserveCapacity(frames.count)
        identity.reserveCapacity(frames.count)
        var reference: [Pose2DJoint]?

        for frame in frames {
            var output = frame
            var swapped = false
            var confidence = swapEnabled ? 0.5 : 1.0
            if swapEnabled, output.joints.count >= AnalysisCoordinateSystem.wholeBody23JointOrder.count,
               let previous = reference {
                let noSwap = legCost(current: output.joints, reference: previous, swapped: false)
                let swap = legCost(current: output.joints, reference: previous, swapped: true)
                if noSwap.isFinite, swap.isFinite {
                    swapped = swap < noSwap * 0.75
                    confidence = min(1, abs(noSwap - swap) / max(1, max(noSwap, swap)))
                }
                if swapped {
                    for pair in JointIndex.sidePairs {
                        output.joints.swapAt(pair.0, pair.1)
                    }
                }
            }
            if output.joints.count >= AnalysisCoordinateSystem.wholeBody23JointOrder.count {
                reference = output.joints
            }
            corrected.append(output)
            identity.append(AnalysisLegIdentityFrame(
                cameraIndex: output.cameraIndex,
                sourceFrame: output.sourceFrame,
                timestampSeconds: output.timestampSeconds,
                leftSource: swapped ? .detectedRight : .detectedLeft,
                rightSource: swapped ? .detectedLeft : .detectedRight,
                swapped: swapped,
                confidence: confidence,
                reason: swapped ? .temporalDP : .none
            ))
        }
        return CorrectedFrames(frames: corrected, identity: identity)
    }

    static func legCost(
        current: [Pose2DJoint],
        reference: [Pose2DJoint],
        swapped: Bool
    ) -> Double {
        let left = [JointIndex.leftHip, JointIndex.leftKnee, JointIndex.leftAnkle]
        let right = [JointIndex.rightHip, JointIndex.rightKnee, JointIndex.rightAnkle]
        var cost = 0.0
        var count = 0
        for (leftIndex, rightIndex) in zip(left, right) {
            let currentLeft = current[swapped ? rightIndex : leftIndex]
            let currentRight = current[swapped ? leftIndex : rightIndex]
            let referenceLeft = reference[leftIndex]
            let referenceRight = reference[rightIndex]
            for pair in [(currentLeft, referenceLeft), (currentRight, referenceRight)]
            where pair.0.score >= 0.15 && pair.1.score >= 0.15 {
                cost += hypot(pair.0.x - pair.1.x, pair.0.y - pair.1.y)
                count += 1
            }
        }
        return count >= 4 ? cost / Double(count) : .infinity
    }

    static func trajectory(_ frames: [Pose2DFrame], joint: Int, fps: Double) -> Trajectory {
        var xs: [Double?] = []
        var ys: [Double?] = []
        var scores: [Double] = []
        for frame in frames {
            guard joint < frame.joints.count else {
                xs.append(nil); ys.append(nil); scores.append(0)
                continue
            }
            let value = frame.joints[joint]
            scores.append(value.score)
            if value.score >= 0.15, value.x.isFinite, value.y.isFinite {
                xs.append(value.x); ys.append(value.y)
            } else {
                xs.append(nil); ys.append(nil)
            }
        }
        let filledX = interpolate(xs)
        let filledY = interpolate(ys)
        return Trajectory(
            rawX: filledX,
            rawY: filledY,
            smoothX: lowpassZeroPhase(filledX, fps: fps, cutoff: 6),
            smoothY: lowpassZeroPhase(filledY, fps: fps, cutoff: 6),
            score: scores
        )
    }

    static func smoothedPoint(
        joint: Int,
        frameIndex: Int,
        fallback: Pose2DJoint,
        trajectories: [Int: Trajectory]
    ) -> AnalysisPoint {
        guard let trajectory = trajectories[joint], frameIndex < trajectory.smoothX.count else {
            return AnalysisPoint(x: fallback.x, y: fallback.y)
        }
        return AnalysisPoint(
            x: trajectory.smoothX[frameIndex],
            y: trajectory.smoothY[frameIndex]
        )
    }

    static func nearestSpeed(
        cameraIndex: Int,
        sourceFrame: Int,
        kinematics: AnalysisKinematicsResult?
    ) -> Double? {
        guard let frames = kinematics?.frames else { return nil }
        return frames
            .filter { $0.cameraIndex == cameraIndex }
            .min(by: { abs($0.sourceFrame - sourceFrame) < abs($1.sourceFrame - sourceFrame) })?
            .speedMPS
    }

    static func interpolate(_ values: [Double?]) -> [Double] {
        let valid = values.indices.filter { values[$0] != nil }
        guard let first = valid.first, let last = valid.last else {
            return Array(repeating: 0, count: values.count)
        }
        var output = Array(repeating: values[first]!, count: values.count)
        for index in first...last where values[index] != nil { output[index] = values[index]! }
        for pair in 1..<valid.count {
            let left = valid[pair - 1], right = valid[pair]
            guard right > left + 1 else { continue }
            for index in (left + 1)..<right {
                let ratio = Double(index - left) / Double(right - left)
                output[index] = output[left] + (output[right] - output[left]) * ratio
            }
        }
        if last + 1 < output.count {
            for index in (last + 1)..<output.count { output[index] = output[last] }
        }
        return output
    }

    static func lowpassZeroPhase(_ input: [Double], fps: Double, cutoff: Double) -> [Double] {
        guard input.count >= 15, fps > 0, cutoff > 0, cutoff < fps / 2 else { return input }
        let k = tan(.pi * cutoff / fps)
        let norm = 1 / (1 + sqrt(2) * k + k * k)
        let b = [k * k * norm, 2 * k * k * norm, k * k * norm]
        let a = [1.0, 2 * (k * k - 1) * norm, (1 - sqrt(2) * k + k * k) * norm]
        let edge = min(9, input.count - 1)
        let left = (1...edge).reversed().map { 2 * input[0] - input[$0] }
        let right = (1...edge).map { 2 * input[input.count - 1] - input[input.count - 1 - $0] }
        let extended = left + input + right
        let forward = filter(extended, b: b, a: a)
        let backward = Array(filter(Array(forward.reversed()), b: b, a: a).reversed())
        return Array(backward.dropFirst(edge).prefix(input.count))
    }

    static func filter(_ input: [Double], b: [Double], a: [Double]) -> [Double] {
        guard let first = input.first else { return [] }
        var z0 = (1 - b[0]) * first
        var z1 = (b[2] - a[2]) * first
        var output: [Double] = []
        for value in input {
            let result = b[0] * value + z0
            let nextZ0 = b[1] * value - a[1] * result + z1
            z1 = b[2] * value - a[2] * result
            z0 = nextZ0
            output.append(result)
        }
        return output
    }

    static func mean(_ values: [Double]) -> Double? {
        values.isEmpty ? nil : values.reduce(0, +) / Double(values.count)
    }

    static func clamp01(_ value: Double) -> Double {
        min(1, max(0, value))
    }
}
