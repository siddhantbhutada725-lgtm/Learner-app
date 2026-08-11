import Foundation
import GRDB
import CryptoKit
import LearningCore
import OSLog

/// Create → **verify** → compress → encrypt → record → prune.
///
/// The verify step is the point. A backup that has never been opened is a belief, not a
/// backup; the failure mode this exists to prevent is discovering at restore time that
/// twelve weeks of snapshots were all truncated (`FR-DAT-05`).
public actor BackupService {
    public enum Kind: String, CaseIterable, Sendable {
        case hourly, daily, weekly, manual, preMigration = "pre_migration"

        /// How many of this kind to keep.
        var retention: Int {
            switch self {
            case .hourly: 24
            case .daily:  30
            case .weekly: 12
            case .manual, .preMigration: .max
            }
        }

        var directory: String {
            switch self {
            case .hourly: "hourly"
            case .daily:  "daily"
            case .weekly: "weekly"
            case .manual, .preMigration: "manual"
            }
        }
    }

    public struct Record: Sendable, Identifiable, Equatable {
        public let id: Int64
        public let url: URL
        public let kind: Kind
        public let byteSize: Int64
        public let sha256: String
        public let schemaVersion: Int
        public let isVerified: Bool
        public let createdAt: Timestamp
    }

    public enum Failure: Error, Equatable {
        case verificationFailed(String)
        case keyUnavailable
        case decryptionFailed
        case unknownKind(String)
    }

    private let database: AppDatabase
    private let paths: StoragePaths
    private let clock: any Clock
    private let fileManager: FileManager
    private let keys: KeyStore
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "backup")

    private static let keyAccount = "database-encryption-key"

    public init(
        database: AppDatabase,
        paths: StoragePaths,
        clock: any Clock,
        fileManager: FileManager = .default
    ) {
        self.database = database
        self.paths = paths
        self.clock = clock
        self.fileManager = fileManager
        self.keys = KeyStore(paths: paths, account: Self.keyAccount)
    }

    /// Where the encryption key ended up, and why. Surfaced in Diagnostics — a silently
    /// degraded key store is exactly the kind of thing that should never be silent.
    public func keyStorageStatus() async -> KeyStore.Status? {
        await keys.status
    }

    // MARK: - Create

    @discardableResult
    public func createBackup(kind: Kind) async throws -> Record {
        let startedAt = clock.now
        let stamp = Self.stampFormatter.string(from: startedAt)
        let directory = paths.backups.appending(path: kind.directory)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        // Work in a scratch directory so a partial backup never appears in the list.
        let scratch = paths.backups.appending(path: ".in-progress-\(UUID().uuidString)")
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: scratch) }

        let plainURL = scratch.appending(path: "praxis.sqlite")

        // SQLite's online backup API, never a file copy — copying a live WAL database
        // produces a file that opens fine and is missing the most recent transactions.
        //
        // The destination is held, checkpointed, and closed explicitly. Leaving it as a
        // temporary is a real bug and not a stylistic one: `sqlite3_backup` reproduces the
        // source's WAL journal mode, so without a TRUNCATE checkpoint the bytes we go on to
        // read are the main file *without* whatever is still sitting in the -wal. The
        // backup would verify, restore, and be quietly missing its most recent data.
        let destination = try DatabaseQueue(path: plainURL.path)
        try await database.reader.backup(to: destination)
        try await destination.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
        try destination.close()

        // Verify before it counts as a backup.
        try verify(at: plainURL)

        let plainData = try Data(contentsOf: plainURL)
        let compressed = try Self.compress(plainData)
        let sealed = try await encrypt(compressed)

        let finalURL = directory.appending(path: "praxis-\(stamp).praxisbackup")
        try sealed.write(to: finalURL.appendingPathExtension("tmp"), options: .atomic)
        _ = try fileManager.replaceItemAt(finalURL,
                                          withItemAt: finalURL.appendingPathExtension("tmp"))

        let digest = SHA256.hash(data: sealed).map { String(format: "%02x", $0) }.joined()
        let record = try await record(
            url: finalURL, kind: kind, byteSize: Int64(sealed.count),
            sha256: digest, verified: true, at: Timestamp(startedAt)
        )

        logger.info("""
            backup \(kind.rawValue, privacy: .public) \
            \(plainData.count / 1024) KB → \(sealed.count / 1024) KB
            """)

        try await prune(kind: kind)
        return record
    }

    /// Opens the copy and checks it. This is what separates a backup from a hope.
    private func verify(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.read { db in
            let integrity = try String.fetchAll(db, sql: "PRAGMA integrity_check")
            guard integrity == ["ok"] else {
                throw Failure.verificationFailed(integrity.joined(separator: "; "))
            }
            let violations = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM pragma_foreign_key_check"
            ) ?? 0
            guard violations == 0 else {
                throw Failure.verificationFailed("\(violations) foreign key violation(s)")
            }
            // A backup that opens but holds no profile row is structurally intact and
            // useless. Cheap sanity check on content, not just on format.
            let profiles = try Int.fetchOne(db, sql: "SELECT count(*) FROM profile") ?? 0
            guard profiles == 1 else {
                throw Failure.verificationFailed("expected 1 profile row, found \(profiles)")
            }
        }
    }

    // MARK: - Restore

    /// Atomic: either the restored database is fully in place, or the current one is
    /// untouched. The pre-restore database is kept — a bad restore is unrecoverable and
    /// disk is cheap (`FR-DAT-08`).
    public func restore(_ record: Record) async throws -> URL {
        let scratch = paths.backups.appending(path: ".restore-\(UUID().uuidString)")
        try fileManager.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: scratch) }

        let sealed = try Data(contentsOf: record.url)
        let plain = try Self.decompress(try await decrypt(sealed))
        let candidate = scratch.appending(path: "praxis.sqlite")
        try plain.write(to: candidate, options: .atomic)

        try verify(at: candidate)   // never swap in something unverified

        let displaced = paths.root.appending(
            path: "praxis.pre-restore-\(Self.stampFormatter.string(from: clock.now)).sqlite"
        )
        if fileManager.fileExists(atPath: paths.database.path) {
            try fileManager.moveItem(at: paths.database, to: displaced)
        }
        // WAL and shm belong to the displaced database; leaving them would corrupt the
        // restored one on first open.
        for suffix in ["-wal", "-shm"] {
            let sidecar = URL(filePath: paths.database.path + suffix)
            try? fileManager.removeItem(at: sidecar)
        }

        try fileManager.moveItem(at: candidate, to: paths.database)
        logger.info("restored from \(record.url.lastPathComponent, privacy: .public)")
        return displaced
    }

    // MARK: - Listing and pruning

    public func list() async throws -> [Record] {
        try await database.read { db in
            try Row.fetchAll(db, sql: "SELECT * FROM backup_record ORDER BY created_at DESC")
                .compactMap(Self.decode)
        }
    }

    public func prune(kind: Kind) async throws {
        guard kind.retention != .max else { return }
        let all = try await list().filter { $0.kind == kind }
        guard all.count > kind.retention else { return }

        for record in all.dropFirst(kind.retention) {
            try? fileManager.removeItem(at: record.url)
            _ = try await database.write { db in
                try db.execute(sql: "DELETE FROM backup_record WHERE id = ?", arguments: [record.id])
            }
        }
    }

    // MARK: - Encryption

    /// ChaCha20-Poly1305: authenticated, so a tampered or truncated backup fails to open
    /// rather than restoring corrupted data (`FR-DAT-06`).
    private func encrypt(_ data: Data) async throws -> Data {
        let key = try await keys.key()
        return try ChaChaPoly.seal(data, using: key).combined
    }

    private func decrypt(_ data: Data) async throws -> Data {
        let key = try await keys.key()
        do {
            return try ChaChaPoly.open(try ChaChaPoly.SealedBox(combined: data), using: key)
        } catch {
            throw Failure.decryptionFailed
        }
    }

    /// Base64 of the raw key, for the user to store somewhere that is not this Mac.
    ///
    /// The realistic disaster is "SSD died, backups are in iCloud, key was on the dead SSD".
    /// A backup without its key is unrecoverable, and that is worth saying out loud once,
    /// in Settings, rather than discovering it during a restore.
    public func exportKeyForSafekeeping() async throws -> Redacted<String> {
        Redacted(try await keys.key().rawBytes.base64EncodedString())
    }

    // MARK: - Compression

    private static func compress(_ data: Data) throws -> Data {
        try (data as NSData).compressed(using: .zlib) as Data
    }

    private static func decompress(_ data: Data) throws -> Data {
        try (data as NSData).decompressed(using: .zlib) as Data
    }

    // MARK: - Records

    private func record(
        url: URL, kind: Kind, byteSize: Int64,
        sha256: String, verified: Bool, at: Timestamp
    ) async throws -> Record {
        let schemaVersion = AppMigrator.currentSchemaVersion
        let id = try await database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO backup_record
                        (path, kind, byte_size, sha256, schema_version, verified, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [url.path, kind.rawValue, byteSize, sha256,
                            schemaVersion, verified ? 1 : 0, at.millis]
            )
            return db.lastInsertedRowID
        }

        return Record(id: id, url: url, kind: kind, byteSize: byteSize, sha256: sha256,
                      schemaVersion: schemaVersion, isVerified: verified, createdAt: at)
    }

    private static func decode(_ row: Row) -> Record? {
        guard let kind = Kind(rawValue: row["kind"]) else { return nil }
        return Record(
            id: row["id"],
            url: URL(filePath: row["path"]),
            kind: kind,
            byteSize: row["byte_size"],
            sha256: row["sha256"],
            schemaVersion: row["schema_version"],
            isVerified: (row["verified"] as Int) == 1,
            createdAt: Timestamp(millis: row["created_at"])
        )
    }

    private static let stampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()
}
