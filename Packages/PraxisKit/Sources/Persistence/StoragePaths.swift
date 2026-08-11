import Foundation

/// The on-disk layout (`docs/04-data-model.md §1`).
///
/// Everything lives in the sandbox container, not `~/Documents`. The container is marked
/// `.noindex` so Spotlight doesn't index raw study content.
public struct StoragePaths: Sendable {
    public let root: URL

    public var database: URL   { root.appending(path: "praxis.sqlite") }
    public var vectors: URL    { root.appending(path: "vectors") }
    public var blobs: URL      { root.appending(path: "blobs") }
    public var models: URL     { root.appending(path: "models") }
    public var prompts: URL    { root.appending(path: "prompts") }
    public var backups: URL    { root.appending(path: "backups") }
    public var quarantine: URL { root.appending(path: "quarantine") }

    public init(root: URL) { self.root = root }

    public static func applicationSupport(
        appName: String = "Praxis",
        fileManager: FileManager = .default
    ) throws -> StoragePaths {
        let base = try fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return StoragePaths(root: base.appending(path: appName))
    }

    /// Creates every directory and marks the root as not-indexed. Idempotent.
    public func createIfNeeded(fileManager: FileManager = .default) throws {
        for url in [root, vectors, blobs, models, prompts, backups, quarantine,
                    backups.appending(path: "hourly"),
                    backups.appending(path: "daily"),
                    backups.appending(path: "weekly")] {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }

        var values = URLResourceValues()
        values.isExcludedFromBackup = false   // Time Machine may back this up; it's the user's data
        var mutableRoot = root
        try? mutableRoot.setResourceValues(values)

        let noIndex = root.appending(path: ".metadata_never_index")
        if !fileManager.fileExists(atPath: noIndex.path) {
            fileManager.createFile(atPath: noIndex.path, contents: nil)
        }
    }

    /// Content-addressed blob location, sharded two levels to keep directory sizes sane.
    public func blob(sha256: String) -> URL {
        precondition(sha256.count >= 4, "sha256 must be a full hex digest")
        let a = String(sha256.prefix(2))
        let b = String(sha256.dropFirst(2).prefix(2))
        return blobs.appending(path: a).appending(path: b).appending(path: sha256)
    }
}
