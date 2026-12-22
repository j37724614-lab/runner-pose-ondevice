import Foundation

/// Server's tracked 2D stream for one camera (sequential_tracked/input_2D): WholeBody23 turned into
/// H36M17, measured in Server's person-centred crop and cleaned as Server cleans it. MotionAGFormer
/// lifts it to 3D; the gait stage reads its ankles, as Server's step analysis does.
enum ServerPose2DStream {
    static let jointCount = 17
    static let valueCountPerFrame = jointCount * 3

    struct FrameMetadata: Sendable, Equatable {
        var cameraIndex: Int
        var sourceFrame: Int
        var timestampSeconds: Double
    }

    /// Server lifts 2D points measured in its person-centred tracking crop, not in the
    /// full frame: Step 1 cuts a square around the runner's box each frame
    /// (core/tracking/crop.py `_fixed_size_crop`), 2D pose runs on that crop, and
    /// MotionAGFormer normalises by the crop side. Normalising full-frame points by the
    /// frame width made the runner a tenth of the input and the 3D body collapsed
    /// (median root-to-joint span 0.08 instead of 0.68).
    struct RunnerCrop: Sendable, Equatable {
        /// core/tracking/debug_output.py `_HRNET_INPUT_ASPECT` and `_CROP_SAFETY_SCALE`.
        static let poseInputAspect = 288.0 / 384.0
        static let safetyScale = 1.25
        /// Server sizes the crop from the largest runner box. Local's detector boxes
        /// swing wider on single frames (one 133x100 box among ~90x55 ones on the clip
        /// where Server's largest was 102x66), and the crop side moves the 3D pose: 167
        /// instead of 128 shifted knee angles by 5-6 degrees. The 95th percentile drops
        /// such frames and gave 130 on that clip.
        static let boxSizePercentile = 95.0

        var side: Int
        var imageWidth: Int
        var imageHeight: Int

        /// `_auto_crop_side_from_bbox_sizes` over the runner's boxes; nil without any box.
        init?(frames: [Pose2DFrame], imageWidth: Int, imageHeight: Int) {
            let boxes = frames.compactMap(Self.box)
            guard let width = Self.percentile(boxes.map { Double(Int($0.x2) - Int($0.x1)) }),
                  let height = Self.percentile(boxes.map { Double(Int($0.y2) - Int($0.y1)) })
            else { return nil }
            let side = max(height, width / Self.poseInputAspect) * Self.safetyScale
            guard side.isFinite, side >= 1 else { return nil }
            self.side = Int(side.rounded(.up))
            self.imageWidth = imageWidth
            self.imageHeight = imageHeight
        }

        /// Top-left corner of the frame's crop window, kept inside the image.
        func origin(for frame: Pose2DFrame) -> (x: Int, y: Int) {
            guard let box = Self.box(frame) else { return (0, 0) }
            func lowerEdge(centre: Int, limit: Int) -> Int {
                let edge = centre - side / 2
                if edge < 0 { return 0 }
                if edge + side > limit { return max(0, limit - side) }
                return edge
            }
            return (
                lowerEdge(centre: Int((box.x1 + box.x2) / 2), limit: imageWidth),
                lowerEdge(centre: Int((box.y1 + box.y2) / 2), limit: imageHeight)
            )
        }

        func inCropCoordinates(_ h36m: H36M2DFrame, from frame: Pose2DFrame) -> H36M2DFrame {
            let corner = origin(for: frame)
            var shifted = h36m
            for offset in stride(from: 0, to: shifted.values.count, by: 3) {
                shifted.values[offset] -= Float(corner.x)
                shifted.values[offset + 1] -= Float(corner.y)
            }
            return shifted
        }

        /// numpy's default (linear) percentile at `boxSizePercentile`.
        static func percentile(_ values: [Double]) -> Double? {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return nil }
            let rank = Double(sorted.count - 1) * boxSizePercentile / 100
            let lower = Int(rank.rounded(.down))
            let upper = Int(rank.rounded(.up))
            return sorted[lower] + (sorted[upper] - sorted[lower]) * (rank - Double(lower))
        }

        /// The tracked box, or the joints' extent for a frame that has none.
        static func box(_ frame: Pose2DFrame) -> Pose2DBoundingBox? {
            if let bbox = frame.bbox { return bbox }
            let xs = frame.joints.map(\.x).filter(\.isFinite)
            let ys = frame.joints.map(\.y).filter(\.isFinite)
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else {
                return nil
            }
            return Pose2DBoundingBox(x1: minX, y1: minY, x2: maxX, y2: maxY)
        }
    }

    /// H36M17 joints Server's step analysis reads (core/steps/records.py `R_ANKLE`, `L_ANKLE`).
    static let rightAnkle = 3
    static let leftAnkle = 6

    /// One camera's tracked frames as Server's input_2D holds them: in its runner crop, cleaned.
    struct CameraStream {
        var crop: RunnerCrop
        /// The camera's frames, in source-frame order.
        var source: [Pose2DFrame]
        /// `source` as cleaned H36M17 in crop pixels.
        var cleaned: [H36M2DFrame]

        /// A cleaned joint back in image pixels, as Server adds the crop offset back.
        func imagePoint(frame index: Int, joint: Int) -> (x: Double, y: Double, score: Double) {
            let corner = crop.origin(for: source[index])
            let values = cleaned[index].values
            return (
                Double(values[joint * 3]) + Double(corner.x),
                Double(values[joint * 3 + 1]) + Double(corner.y),
                Double(values[joint * 3 + 2])
            )
        }
    }

    /// The stream of one camera's valid WholeBody23 frames (already in source-frame order);
    /// nil when none has a runner box.
    static func camera(_ frames: [Pose2DFrame], imageWidth: Int, imageHeight: Int) -> CameraStream? {
        guard let crop = RunnerCrop(frames: frames, imageWidth: imageWidth, imageHeight: imageHeight) else {
            return nil
        }
        let cleanedFrames = cleaned(
            frames.map { crop.inCropCoordinates(convertWholeBody23ToH36M17($0), from: $0) },
            boxHeights: frames.map { RunnerCrop.box($0).map { $0.y2 - $0.y1 } ?? 0 }
        )
        return CameraStream(crop: crop, source: frames, cleaned: cleanedFrames)
    }

    /// Server's 2D cleanup (Keypoint2DCleanup) over one camera's frames in crop pixels;
    /// confidences stay as they are.
    static func cleaned(_ frames: [H36M2DFrame], boxHeights: [Double]) -> [H36M2DFrame] {
        let points = frames.map { frame in
            (0..<jointCount).map { SIMD2(Double(frame.values[$0 * 3]), Double(frame.values[$0 * 3 + 1])) }
        }
        let scores = frames.map { frame in (0..<jointCount).map { Double(frame.values[$0 * 3 + 2]) } }
        let cleanedPoints = Keypoint2DCleanup.clean(points: points, scores: scores, boxHeights: boxHeights)
        return zip(frames, cleanedPoints).map { frame, joints in
            var cleanedFrame = frame
            for (joint, point) in joints.enumerated() {
                cleanedFrame.values[joint * 3] = Float(point.x)
                cleanedFrame.values[joint * 3 + 1] = Float(point.y)
            }
            return cleanedFrame
        }
    }

    struct H36M2DFrame: Sendable, Equatable {
        var metadata: FrameMetadata
        /// 17 joints, each x/y/confidence.
        var values: [Float]
    }

    static func convertWholeBody23ToH36M17(_ frame: Pose2DFrame) -> H36M2DFrame {
        precondition(frame.joints.count == 23)
        var output = Array(repeating: Float(0), count: valueCountPerFrame)

        func point(_ index: Int) -> (Float, Float, Float) {
            let joint = frame.joints[index]
            return (Float(joint.x), Float(joint.y), Float(joint.score))
        }
        func set(_ index: Int, _ value: (Float, Float, Float)) {
            output[index * 3] = value.0
            output[index * 3 + 1] = value.1
            output[index * 3 + 2] = value.2
        }
        func mean(_ indices: [Int]) -> (Float, Float, Float) {
            let points = indices.map(point)
            let count = Float(points.count)
            return (
                points.reduce(0) { $0 + $1.0 } / count,
                points.reduce(0) { $0 + $1.1 } / count,
                points.reduce(0) { $0 + $1.2 } / count
            )
        }

        let shoulder = mean([5, 6])
        let pelvis = mean([11, 12])
        let torsoMean = mean([5, 6, 11, 12])
        let nose = point(0)
        let face = mean([1, 2, 3, 4])

        set(0, pelvis)
        set(1, point(12))
        set(2, point(14))
        set(3, point(16))
        set(4, point(11))
        set(5, point(13))
        set(6, point(15))
        set(8, (
            shoulder.0 + (nose.0 - shoulder.0) / 3,
            shoulder.1 + (nose.1 - shoulder.1) / 3,
            shoulder.2
        ))
        let thorax = (output[24], output[25], output[26])
        set(7, (
            torsoMean.0 + 2 * (torsoMean.0 - (pelvis.0 + thorax.0) / 2),
            torsoMean.1,
            (pelvis.2 + shoulder.2) / 2
        ))
        set(9, (
            nose.0 - (nose.0 - shoulder.0) / 4,
            nose.1 - (nose.1 - shoulder.1) / 4,
            nose.2
        ))
        set(10, (
            face.0,
            point(1).1 + point(2).1 - nose.1,
            face.2
        ))
        set(11, point(5))
        set(12, point(7))
        set(13, point(9))
        set(14, point(6))
        set(15, point(8))
        set(16, point(10))

        return H36M2DFrame(
            metadata: FrameMetadata(
                cameraIndex: frame.cameraIndex,
                sourceFrame: frame.sourceFrame,
                timestampSeconds: frame.timestampSeconds
            ),
            values: output
        )
    }
}
