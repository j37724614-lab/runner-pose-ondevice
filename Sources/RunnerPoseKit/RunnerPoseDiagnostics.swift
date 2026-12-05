import CoreVideo
import Foundation

public enum RunnerPoseDiagnostics {
    @available(*, deprecated, message: "Use runDummyInput(config:includeDetector:includePose:) to test the configured pose model.")
    public static func runDummyInput(
        config: Config = Config(),
        includeDetector: Bool = true,
        includeHRNet: Bool
    ) async -> [String] {
        var hrnetConfig = config
        hrnetConfig.poseModelID = PoseModelCatalog.defaultModelID
        return await runDummyInput(config: hrnetConfig, includeDetector: includeDetector, includePose: includeHRNet)
    }

    public static func runDummyInput(
        config: Config = Config(),
        includeDetector: Bool = true,
        includePose: Bool = true
    ) async -> [String] {
        var lines: [String] = []

        func record(_ message: String) {
            lines.append(message)
            DebugLog.mark("Dummy: \(message)")
        }

        record("begin detector=\(config.detectorModel.rawValue) pose=\(config.poseModelID) computeUnits=\(config.computeUnits)")

        if includeDetector {
            do {
                let detector = try DetectorFactory.make(config)

                let detectorWarmupStart = Date()
                try await withTimeout(seconds: 20, label: "detector warmUp") {
                    await detector.warmUp()
                }
                record("detector warmUp ok ms=\(milliseconds(since: detectorWarmupStart))")

                let detectStart = Date()
                let detections = try await withTimeout(seconds: 20, label: "detector dummy detect") {
                    let frame = try blankPixelBuffer(width: config.detectorImageSize, height: config.detectorImageSize)
                    return try await detector.detect(
                        frame,
                        frameSize: CGSize(width: config.detectorImageSize, height: config.detectorImageSize)
                    )
                }
                record("detector dummy detect ok detections=\(detections.count) ms=\(milliseconds(since: detectStart))")
            } catch {
                record("detector failed: \(error)")
            }
        } else {
            record("detector skipped")
        }

        if includePose {
            do {
                let summary = try await withTimeout(seconds: 40, label: "\(config.poseModelID) load and dummy predict") {
                    let spec = try PoseModelCatalog.runnableSpec(named: config.poseModelID)
                    let estimator = try PoseModelCatalog.makeEstimator(for: spec, config: config)
                    let crop = try blankPixelBuffer(width: spec.input.width, height: spec.input.height)
                    let predictStart = Date()
                    let output = try estimator.predictOutput(crop: crop)
                    let predictMs = milliseconds(since: predictStart)
                    let shapes: String
                    switch output {
                    case .heatmap(let heatmap):
                        shapes = "heatmap=\(heatmap.shape.map(\.intValue))"
                    case .simcc(let x, let y):
                        shapes = "simcc_x=\(x.shape.map(\.intValue)) simcc_y=\(y.shape.map(\.intValue))"
                    }
                    let loadMs = Int(estimator.loadSeconds * 1_000)
                    return "\(estimator.modelID) dummy predict ok \(shapes) load_ms=\(loadMs) predict_ms=\(predictMs)"
                }
                record(summary)
            } catch {
                record("\(config.poseModelID) failed: \(error)")
            }
        } else {
            record("pose skipped")
        }

        record("end")
        return lines
    }

    private static func blankPixelBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:],
        ]
        let status = CVPixelBufferCreate(
            nil,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer else {
            throw RunnerPoseError.cropWarpSetup(status)
        }
        return pixelBuffer
    }

    private static func milliseconds(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    private static func withTimeout<T: Sendable>(
        seconds: UInt64,
        label: String,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let state = TimeoutState<T>()
        let operationTask = Task.detached {
            do {
                await state.finish(.success(try await operation()))
            } catch {
                await state.finish(.failure(error))
            }
        }
        let timeoutTask = Task.detached {
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            await state.finish(.failure(DiagnosticTimeoutError(label: label, seconds: seconds)))
        }

        let result = await state.value()
        operationTask.cancel()
        timeoutTask.cancel()
        return try result.get()
    }
}

private actor TimeoutState<T: Sendable> {
    private var result: Result<T, Error>?
    private var waiters: [CheckedContinuation<Result<T, Error>, Never>] = []

    func finish(_ result: Result<T, Error>) {
        guard self.result == nil else { return }
        self.result = result
        let waiters = self.waiters
        self.waiters.removeAll()
        for waiter in waiters {
            waiter.resume(returning: result)
        }
    }

    func value() async -> Result<T, Error> {
        if let result { return result }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

private struct DiagnosticTimeoutError: Error, CustomStringConvertible {
    var label: String
    var seconds: UInt64

    var description: String {
        "\(label) timed out after \(seconds)s"
    }
}
