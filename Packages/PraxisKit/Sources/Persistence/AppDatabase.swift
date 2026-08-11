import Foundation
import GRDB
import LearningCore
import OSLog

/// The system of record.
///
/// Named `AppDatabase` rather than `Database` to avoid shadowing `GRDB.Database`, which
/// appears in every closure below.
///
/// Everything else in the app — view state, caches, AI outputs, rollups, indexes — is
/// derived from this and can be discarded and rebuilt. Anything that cannot be rebuilt from
/// here is a bug (`docs/00-vision.md`, principle 1).
public actor AppDatabase {
    private let pool: DatabasePool
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "database")

    public nonisolated let path: String

    // MARK: - Lifecycle

    /// Opens (creating if needed) the database at `url` and runs any pending migrations.
    public init(url: URL, migrator: DatabaseMigrator = AppMigrator.current) throws {
        self.path = url.path
        let pool = try DatabasePool(path: url.path, configuration: Self.configuration())

        // `auto_vacuum` is a write, so it cannot live in `prepareDatabase` — that closure
        // also runs on the pool's read-only reader connections. It must also be set before
        // any table exists; afterwards changing it requires a full VACUUM.
        try pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA auto_vacuum = INCREMENTAL")
        }

        try migrator.migrate(pool)
        self.pool = pool
    }

    /// A throwaway database in a temporary directory, for tests.
    ///
    /// On disk rather than in memory on purpose: `DatabasePool` needs a real file for WAL,
    /// and tests that don't exercise WAL wouldn't be testing the thing that actually runs.
    /// We never mock SQLite (`docs/15-testing.md §1`).
    public static func temporary(
        migrator: DatabaseMigrator = AppMigrator.current
    ) throws -> (database: AppDatabase, directory: URL) {
        let dir = URL.temporaryDirectory.appending(path: "praxis-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try AppDatabase(url: dir.appending(path: "praxis.sqlite"), migrator: migrator)
        return (db, dir)
    }

    private static func configuration() -> Configuration {
        var config = Configuration()

        // Wait rather than fail when the writer is busy. 5 s is generous for a single-user
        // app and turns a spurious SQLITE_BUSY into a brief pause.
        config.busyMode = .timeout(5)
        config.maximumReaderCount = 4

        // Runs for every connection in the pool, readers included — so nothing here may
        // require write access.
        config.prepareDatabase { db in
            // synchronous=NORMAL under WAL is safe against application crashes and loses at
            // most the most recent transactions on power loss. `writeDurable` raises this to
            // FULL for the three transaction classes that must never be lost.
            try db.execute(sql: "PRAGMA synchronous = NORMAL")
            try db.execute(sql: "PRAGMA cache_size = -20000")       // 20 MB
            try db.execute(sql: "PRAGMA mmap_size = 268435456")     // 256 MB
            try db.execute(sql: "PRAGMA temp_store = MEMORY")
            try db.execute(sql: "PRAGMA wal_autocheckpoint = 1000")
        }

        return config
    }

    // MARK: - Access

    /// Concurrent read. Never blocks on the writer (WAL).
    public func read<T: Sendable>(
        _ body: @Sendable @escaping (GRDB.Database) throws -> T
    ) async throws -> T {
        try await pool.read(body)
    }

    /// Serialised write in a transaction, at `synchronous = NORMAL`.
    ///
    /// Use for anything regenerable: provisioning, rollups, caches, embeddings, imports.
    public func write<T: Sendable>(
        _ body: @Sendable @escaping (GRDB.Database) throws -> T
    ) async throws -> T {
        try await pool.write(body)
    }

    /// Serialised write in a transaction, at `synchronous = FULL`.
    ///
    /// **Use only for the user's actual work**: attempt submission, review ratings, and
    /// session checkpoints on segment transition. These are irreplaceable — a lost attempt
    /// is lost effort and a lost review corrupts the FSRS model. Everything else pays the
    /// fsync cost for nothing (`docs/04-data-model.md §9`).
    public func writeDurable<T: Sendable>(
        _ body: @Sendable @escaping (GRDB.Database) throws -> T
    ) async throws -> T {
        // The pragma must be set outside a transaction to take effect, so the transaction is
        // opened explicitly rather than by GRDB's `write`.
        try await pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA synchronous = FULL")
            defer {
                do { try db.execute(sql: "PRAGMA synchronous = NORMAL") }
                catch { /* connection is being torn down; next open re-applies it */ }
            }

            var result: T?
            try db.inTransaction(.immediate) {
                result = try body(db)
                return .commit
            }
            // Non-nil unless `inTransaction` returned without running the body, which it
            // cannot do without throwing first.
            return result!
        }
    }

    /// Observe a query, computing on a background queue and delivering on the main actor.
    ///
    /// Never observe on the main queue — a write elsewhere in the app would then recompute
    /// the observation on the main thread and stutter the UI (`docs/13-performance.md §10`).
    public nonisolated func observe<T: Sendable>(
        _ observation: ValueObservation<ValueReducers.Fetch<T>>
    ) -> AsyncValueObservation<T> {
        observation.values(in: pool, scheduling: .async(onQueue: .main))
    }

    // MARK: - Health

    public struct IntegrityResult: Sendable, Equatable {
        public let isOK: Bool
        public let problems: [String]
        public let foreignKeyViolations: Int
    }

    /// Run on launch when the previous run did not exit cleanly.
    public func integrityCheck() async throws -> IntegrityResult {
        try await pool.read { db in
            let rows = try String.fetchAll(db, sql: "PRAGMA integrity_check")
            let fkCount = try Int.fetchOne(
                db, sql: "SELECT count(*) FROM pragma_foreign_key_check"
            ) ?? 0
            let ok = rows == ["ok"] && fkCount == 0
            return IntegrityResult(
                isOK: ok,
                problems: rows == ["ok"] ? [] : rows,
                foreignKeyViolations: fkCount
            )
        }
    }

    /// Truncating checkpoint. Called on terminate and after bulk work so the `-wal` file
    /// doesn't grow unbounded.
    public func checkpoint() async throws {
        _ = try await pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    /// Bounded incremental vacuum. Called on quit — never a blocking full `VACUUM`.
    public func vacuumStep(pages: Int = 200) async throws {
        _ = try await pool.writeWithoutTransaction { db in
            try db.execute(sql: "PRAGMA incremental_vacuum(\(pages))")
        }
    }

    /// Refresh the query planner's statistics. After migrations and monthly.
    public func analyze() async throws {
        _ = try await pool.write { db in try db.execute(sql: "ANALYZE") }
    }

    /// Byte size of the main database file, for Diagnostics.
    public func fileSize() async throws -> Int64 {
        try await pool.read { db in
            let pageCount = try Int64.fetchOne(db, sql: "PRAGMA page_count") ?? 0
            let pageSize = try Int64.fetchOne(db, sql: "PRAGMA page_size") ?? 0
            return pageCount * pageSize
        }
    }

    /// Exposed for `BackupService`, which uses SQLite's online backup API rather than a file
    /// copy — copying a live WAL database produces a corrupt backup.
    public nonisolated var reader: any DatabaseReader { pool }
    public nonisolated var writer: any DatabaseWriter { pool }
}
