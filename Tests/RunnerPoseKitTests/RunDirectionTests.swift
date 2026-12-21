import Foundation
import XCTest
@testable import RunnerPoseKit

final class RunDirectionTests: XCTestCase {
    func testRunnerMovingTowardsTheStartLineIsReversed() {
        // 2026-12-21 iPad case: the runner crosses from the end line (span) to the start line.
        let samples = [(0, 1000.0), (15, 820.0), (30, 610.0), (45, 400.0), (60, 190.0)]
            .map { (frame: $0.0, projection: $0.1) }
        XCTAssertTrue(RunDirection.runsAgainstLines(samples, pixelSpan: 1029))
    }

    func testRunnerMovingTowardsTheEndLineKeepsTheClickedDirection() {
        let samples = [(0, 50.0), (15, 260.0), (30, 470.0), (45, 690.0)]
            .map { (frame: $0.0, projection: $0.1) }
        XCTAssertFalse(RunDirection.runsAgainstLines(samples, pixelSpan: 1029))
    }

    func testStandingPersonOrTooFewHitsKeepTheClickedDirection() {
        let standing = [(0, 500.0), (15, 480.0), (30, 510.0), (45, 470.0)]
            .map { (frame: $0.0, projection: $0.1) }
        XCTAssertFalse(RunDirection.runsAgainstLines(standing, pixelSpan: 1029))
        let twoHits = [(0, 900.0), (15, 100.0)].map { (frame: $0.0, projection: $0.1) }
        XCTAssertFalse(RunDirection.runsAgainstLines(twoHits, pixelSpan: 1029))
    }

    func testReversedRegionSwapsStartAndEnd() throws {
        let region = RunnerRegionOfInterest(points: [
            RunnerRegionPoint(x: 100, y: 300), RunnerRegionPoint(x: 1100, y: 300),
            RunnerRegionPoint(x: 1110, y: 600), RunnerRegionPoint(x: 90, y: 600),
        ])
        let reversed = region.reversed

        XCTAssertEqual(reversed.startMidpoint, region.endMidpoint)
        XCTAssertEqual(reversed.endMidpoint, region.startMidpoint)
        XCTAssertEqual(reversed.pixelSpan, region.pixelSpan)
        let nearEnd = RunnerRegionPoint(x: 1000, y: 450)
        let span = try XCTUnwrap(region.pixelSpan)
        XCTAssertEqual(
            try XCTUnwrap(reversed.projection(nearEnd)),
            span - (try XCTUnwrap(region.projection(nearEnd))),
            accuracy: 1e-9
        )
        XCTAssertEqual(reversed.reversed, region)
    }
}

final class CompiledModelCacheTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    func testCompilesOnceAndReusesTheSamePath() throws {
        let source = try makePackage(manifest: "v1")
        var compiles = 0
        let compile: (URL) throws -> URL = { _ in compiles += 1; return try self.fakeCompiled() }
        let cache = root.appendingPathComponent("CompiledModels")

        let first = try CompiledModelCache.url(for: source, cacheRoot: cache, compile: compile)
        let second = try CompiledModelCache.url(for: source, cacheRoot: cache, compile: compile)

        XCTAssertEqual(compiles, 1)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.pathExtension, "mlmodelc")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.appendingPathComponent("model.mil").path))
    }

    func testReexportedModelReplacesTheStaleEntry() throws {
        let cache = root.appendingPathComponent("CompiledModels")
        let compile: (URL) throws -> URL = { _ in try self.fakeCompiled() }
        let old = try CompiledModelCache.url(for: try makePackage(manifest: "v1"), cacheRoot: cache, compile: compile)

        let new = try CompiledModelCache.url(for: try makePackage(manifest: "v2"), cacheRoot: cache, compile: compile)

        XCTAssertNotEqual(old, new)
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: new.path))
    }

    func testCompiledModelIsReturnedUnchanged() throws {
        let compiled = root.appendingPathComponent("Model.mlmodelc", isDirectory: true)
        XCTAssertFalse(CompiledModelCache.needsCompile(compiled))
        XCTAssertEqual(try CompiledModelCache.url(for: compiled), compiled)
    }

    private func makePackage(manifest: String) throws -> URL {
        let package = root.appendingPathComponent("Model.mlpackage", isDirectory: true)
        try? FileManager.default.removeItem(at: package)
        let weights = package.appendingPathComponent("Data/com.apple.CoreML/weights", isDirectory: true)
        try FileManager.default.createDirectory(at: weights, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(to: weights.appendingPathComponent("weight.bin"))
        try Data(manifest.utf8).write(to: package.appendingPathComponent("Manifest.json"))
        return package
    }

    private func fakeCompiled() throws -> URL {
        let output = root.appendingPathComponent("tmp-\(UUID().uuidString).mlmodelc", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("program".utf8).write(to: output.appendingPathComponent("model.mil"))
        return output
    }
}
