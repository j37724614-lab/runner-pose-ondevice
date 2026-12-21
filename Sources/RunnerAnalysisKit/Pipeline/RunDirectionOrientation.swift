import Foundation

extension AnalysisCalibration {
    /// The calibration for a runner who moves from the clicked end line towards the clicked
    /// start line: the two lines are swapped and the world X of the homography points is
    /// mirrored, so distance keeps growing along the run. Mirrors the Server's
    /// `reverse_run_direction` and `mirror_world_x` (core/tracking/run_direction.py).
    /// A calibration without both lines is returned unchanged, as on the Server.
    var turnedAround: AnalysisCalibration {
        guard startLine != nil, endLine != nil else { return self }
        var turned = self
        turned.startLine = endLine
        turned.endLine = startLine
        if let world = homographyWorldPointsM, !world.isEmpty {
            let xs = world.map(\.x)
            let total = xs.min()! + xs.max()!
            turned.homographyWorldPointsM = world.map { AnalysisPoint(x: total - $0.x, y: $0.y) }
        }
        return turned
    }
}

extension AnalysisRequest {
    /// This request with the calibration of every camera in `cameraIndices` turned around.
    /// The 2D stage decides which cameras run against their lines; the later stages
    /// (3D, kinematics, gait) must see the same lines it tracked with.
    func turningAround(cameraIndices: Set<Int>) -> AnalysisRequest {
        guard !cameraIndices.isEmpty else { return self }
        var turned = self
        turned.cameras = cameras.map { camera in
            guard cameraIndices.contains(camera.cameraIndex), let calibration = camera.calibration else {
                return camera
            }
            var camera = camera
            camera.calibration = calibration.turnedAround
            return camera
        }
        return turned
    }
}
