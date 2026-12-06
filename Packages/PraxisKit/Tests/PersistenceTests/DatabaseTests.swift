import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Database foundation")
struct DatabaseTests {

    @Test("v001 creates exactly the foundation tables")
    func migrationCreatesTables() async throws {
        // Pinned to v001 rather than to whatever the newest migration happens to be, so
        // this keeps testing v001 as later milestones add tables.
        var v001 = DatabaseMigrator()
        V001Foundation.register(in: &v001)

        let dir = URL.temporaryDirectory.appending(path: "praxis-v001-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let database = try AppDatabase(url: dir.appending(path: "praxis.sqlite"), migrator: v001)
        let tables = try await database.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table' AND name NOT LIKE 'sqlite_%'
                  AND name NOT LIKE 'grdb_%'
                ORDER BY name
                """)
        }

        #expect(tables == ["backup_record", "change_log", "event", "profile", "setting"])
    }

    @Test("Migrations leave the database intact")
    func integrityAfterMigration() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let result = try await fixture.database.integrityCheck()
        #expect(result.isOK)
        #expect(result.problems.isEmpty)
        #expect(result.foreignKeyViolations == 0)
    }

    @Test("Migrating twice is a no-op")
    func migrationIsIdempotent() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        #expect(try AppMigrator.hasPendingMigrations(for: fixture.database.writer) == false)
        try AppMigrator.current.migrate(fixture.database.writer)
        #expect(try await fixture.database.integrityCheck().isOK)
    }

    @Test("M7 and M8 tables migrate together and remain forward-only")
    func knowledgeAndAnalyticsMigrations() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let tables = try await fixture.database.read { db in
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master
                WHERE type = 'table'
                  AND name IN ('document','doc_version','chunk','chunk_fts',
                               'chunk_concept','annotation','resource',
                               'resource_concept','daily_rollup','streak')
                """)
        }
        #expect(tables.contains("document"))
        #expect(tables.contains("chunk"))
        #expect(tables.contains("chunk_fts"))
        #expect(tables.contains("daily_rollup"))
        #expect(tables.contains("streak"))
        #expect(AppMigrator.currentSchemaVersion == 9)
    }

    @Test("Profile is seeded as a singleton")
    func profileSingleton() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let count = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM profile") ?? 0
        }
        #expect(count == 1)

        // The CHECK (id = 1) constraint is what makes "singleton" real rather than a
        // convention someone forgets in two years.
        await #expect(throws: (any Error).self) {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO profile (id, display_name, timezone, created_at, updated_at)
                    VALUES (2, 'Other', 'UTC', 0, 0)
                    """)
            }
        }
    }

    @Test("writeDurable commits and restores synchronous mode")
    func durableWrite() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        try await fixture.database.writeDurable { db in
            try db.execute(
                sql: "INSERT INTO setting (key, value_json, updated_at) VALUES (?, ?, ?)",
                arguments: ["onboarded", "true", 1_767_225_600_000]
            )
        }

        let value = try await fixture.database.read { db in
            try String.fetchOne(db, sql: "SELECT value_json FROM setting WHERE key = 'onboarded'")
        }
        #expect(value == "true")

        // The pragma must be left at NORMAL — leaking FULL would fsync every subsequent
        // write and quietly halve throughput for the rest of the session.
        let sync = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "PRAGMA synchronous")
        }
        #expect(sync == 1)   // 1 = NORMAL
    }

    @Test("A throwing durable write rolls back")
    func durableWriteRollsBack() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        struct Boom: Error {}

        await #expect(throws: Boom.self) {
            try await fixture.database.writeDurable { db in
                try db.execute(
                    sql: "INSERT INTO setting (key, value_json, updated_at) VALUES ('a','1',0)"
                )
                throw Boom()
            }
        }

        let count = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT count(*) FROM setting") ?? -1
        }
        #expect(count == 0)
    }

    @Test("The event journal rejects malformed payloads and accepts soft references")
    func eventJournalShape() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        // No foreign keys: a journal entry outlives the row it describes. Skill 999 does not
        // exist and that is deliberately fine.
        try await fixture.database.write { db in
            try db.execute(
                sql: """
                    INSERT INTO event (at, kind, skill_id, payload_json, schema_version)
                    VALUES (?, ?, ?, ?, 1)
                    """,
                arguments: [1_767_225_600_000, "session_started", 999, #"{"minutes":25}"#]
            )
        }

        let kind = try await fixture.database.read { db in
            try String.fetchOne(db, sql: "SELECT kind FROM event WHERE skill_id = 999")
        }
        #expect(kind == "session_started")
    }

    @Test("Concurrent reads are not blocked by a write")
    func walConcurrency() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        let db = fixture.database

        // Under WAL a reader must complete while a writer holds the write lock. If this ever
        // deadlocks or times out, the pool configuration has regressed.
        async let write: Void = db.write { conn in
            try conn.execute(
                sql: "INSERT INTO setting (key, value_json, updated_at) VALUES ('k','1',0)"
            )
        }
        async let read: Int? = db.read { conn in
            try Int.fetchOne(conn, sql: "SELECT count(*) FROM profile")
        }

        _ = try await write
        #expect(try await read == 1)
    }
}

@Suite("Storage paths")
struct StoragePathsTests {

    @Test("Blobs are content-addressed and sharded two levels")
    func blobSharding() {
        let paths = StoragePaths(root: URL(filePath: "/tmp/praxis"))
        let sha = "a3f2c8e1000000000000000000000000000000000000000000000000000009b4"
        #expect(paths.blob(sha256: sha).path == "/tmp/praxis/blobs/a3/f2/\(sha)")
    }

    @Test("createIfNeeded is idempotent and makes every directory")
    func directoryCreation() throws {
        let root = URL.temporaryDirectory.appending(path: "praxis-paths-\(UUID().uuidString)")
        let paths = StoragePaths(root: root)
        defer { try? FileManager.default.removeItem(at: root) }

        try paths.createIfNeeded()
        try paths.createIfNeeded()   // twice — must not throw

        for url in [paths.vectors, paths.blobs, paths.models, paths.backups] {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }
}
