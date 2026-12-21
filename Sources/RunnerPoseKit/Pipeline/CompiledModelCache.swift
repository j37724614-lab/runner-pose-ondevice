import CoreML
import CryptoKit
import Foundation

/// The URL to hand `MLModel(contentsOf:)` for a bundled model.
///
/// A build that leaves models as source `.mlpackage` / `.mlmodel` would otherwise need
/// `MLModel.compileModel` on every load. That writes a fresh copy of the whole model to a
/// new temporary folder each time (never removed), and because the compiled path changes,
/// Core ML cannot reuse its Neural Engine compilation either, so `ANECompilerService`
/// recompiles and writes again. On 2026-12-21 this showed up as ~1 GB of disk writes on an
/// iPad and a 3D model load that never finished on the second run.
///
/// Here a source model is compiled once into `Caches/CompiledModels/<name>-<key>.mlmodelc`
/// and that same path is returned on later runs and launches. `key` comes from the source's
/// file sizes and its Manifest, so a re-exported model in a new build gets its own entry and
/// the stale one is removed. A model that is already `.mlmodelc` is returned unchanged.
public enum CompiledModelCache {
    public static func url(for source: URL) throws -> URL {
        guard needsCompile(source) else { return source }
        return try url(for: source, cacheRoot: defaultRoot())
    }

    static func needsCompile(_ source: URL) -> Bool {
        source.pathExtension != "mlmodelc"
    }

    /// Internal seam: tests pass their own root and compiler.
    static func url(
        for source: URL,
        cacheRoot: URL,
        compile: (URL) throws -> URL = { try MLModel.compileModel(at: $0) }
    ) throws -> URL {
        let fileManager = FileManager.default
        let name = source.deletingPathExtension().lastPathComponent
        let destination = cacheRoot.appendingPathComponent(
            "\(name)-\(try key(for: source)).mlmodelc",
            isDirectory: true
        )
        if fileManager.fileExists(atPath: destination.path) { return destination }

        try fileManager.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        let compiled = try compile(source)
        defer { try? fileManager.removeItem(at: compiled) }
        removeStaleEntries(named: name, in: cacheRoot, keeping: destination)
        do {
            try fileManager.moveItem(at: compiled, to: destination)
        } catch {
            // Another load may have compiled the same model first; its copy is identical.
            if !fileManager.fileExists(atPath: destination.path) {
                try fileManager.copyItem(at: compiled, to: destination)
            }
        }
        return destination
    }

    /// Changes whenever the source model changes: every file's relative path and size,
    /// plus the package Manifest (its item identifiers change on each export).
    static func key(for source: URL) throws -> String {
        var hasher = SHA256()
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: source.path])
        }
        if isDirectory.boolValue {
            let base = source.standardizedFileURL.path
            let files = (fileManager.enumerator(
                at: source,
                includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]
            )?.allObjects as? [URL] ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }
                .map { (url: $0, relative: String($0.standardizedFileURL.path.dropFirst(base.count))) }
                .sorted { $0.relative < $1.relative }
            for file in files {
                let size = (try? file.url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
                hasher.update(data: Data("\(file.relative):\(size)\n".utf8))
            }
            let manifest = source.appendingPathComponent("Manifest.json")
            if let data = try? Data(contentsOf: manifest) {
                hasher.update(data: data)
            }
        } else {
            hasher.update(data: try Data(contentsOf: source))
        }
        return hasher.finalize().prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func removeStaleEntries(named name: String, in root: URL, keeping current: URL) {
        let fileManager = FileManager.default
        let entries = (try? fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for entry in entries
        where entry.lastPathComponent.hasPrefix("\(name)-") && entry.lastPathComponent != current.lastPathComponent {
            try? fileManager.removeItem(at: entry)
        }
        // The earlier HRNet cache sat directly in Caches under the bare model name.
        let legacy = root.deletingLastPathComponent().appendingPathComponent("\(name).mlmodelc")
        try? fileManager.removeItem(at: legacy)
    }

    private static func defaultRoot() throws -> URL {
        try FileManager.default.url(
            for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ).appendingPathComponent("CompiledModels", isDirectory: true)
    }
}
