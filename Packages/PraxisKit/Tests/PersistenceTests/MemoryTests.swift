import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Schema v006")
struct V006MigrationTests {

    @Test("v006 adds the card and review tables")
    func addsTables() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let tables = try await fixture.database.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        #expect(tables.contains("card"))
        #expect(tables.contains("review"))
        // Deliberately not asserting `currentSchemaVersion` here. This test is about what
        // v006 adds, and pinning the *global* version in every migration's suite means each
        // new migration breaks all the older ones. The newest migration's test owns it.
    }

    /// `NFR-REL-05`. A real v005 database with real rows in it, migrated forward.
    @Test("A v005 database migrates forward with its session data intact")
    func migratesFromV005() async throws {
        var migrator = DatabaseMigrator()
        V001Foundation.register(in: &migrator)
        V002Knowledge.register(in: &migrator)
        V003AI.register(in: &migrator)
        V004Planning.register(in: &migrator)
        V005Session.register(in: &migrator)

        let dir = URL.temporaryDirectory.appending(path: "praxis-v005-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let old = try AppDatabase(url: dir.appending(path: "praxis.sqlite"), migrator: migrator)
        try await old.write { db in
            let domainID = try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM domain")!
            try db.execute(sql: """
                INSERT INTO skill (id, uuid, domain_id, name, created_at, updated_at)
                VALUES (1, 's', ?, 'DSA', 0, 0)
                """, arguments: [domainID])
            try db.execute(sql: """
                INSERT INTO concept (id, uuid, skill_id, name, created_at, updated_at)
                VALUES (1, 'c', 1, 'Hash Tables', 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO item (id, uuid, skill_id, kind, difficulty_band, prompt_md,
                                  origin, content_hash, created_at, updated_at)
                VALUES (1, 'i', 1, 'mcq', 'medium', 'Q?', 'ai', 'hash', 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO session (id, uuid, skill_id, kind, started_at, created_at, updated_at)
                VALUES (1, 'sess', 1, 'study', 0, 0, 0)
                """)
        }
        try await old.checkpoint()

        let migrated = try AppDatabase(url: dir.appending(path: "praxis.sqlite"),
                                       migrator: AppMigrator.current)
        #expect(try await migrated.integrityCheck().isOK)

        // The v005 rows survive, and the new tables can reference them.
        try await migrated.write { db in
            try db.execute(sql: """
                INSERT INTO card (id, uuid, concept_id, item_id, front_md, back_md,
                                  created_at, updated_at)
                VALUES (1, 'card', 1, 1, 'front', 'back', 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO review (card_id, session_id, reviewed_at, rating, duration_ms,
                                    state_before, stability_before, difficulty_before,
                                    elapsed_days, stability_after, difficulty_after,
                                    scheduled_days)
                VALUES (1, 1, 0, 3, 1200, 0, 0, 0, 0, 3.1, 5.2, 3)
                """)
        }
        let counts = try await migrated.read { db in
            [try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM card") ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM review") ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item") ?? 0]
        }
        #expect(counts == [1, 1, 1])
    }

    @Test("A rating outside 1...4 is refused")
    func ratingIsBounded() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedCard(fixture)

        for rating in [0, 5, -1] {
            await #expect(throws: (any Error).self) {
                try await fixture.database.write { db in
                    try db.execute(sql: """
                        INSERT INTO review (card_id, reviewed_at, rating, duration_ms,
                                            state_before, stability_before, difficulty_before,
                                            elapsed_days, stability_after, difficulty_after,
                                            scheduled_days)
                        VALUES (1, 0, ?, 0, 0, 0, 0, 0, 0, 0, 0)
                        """, arguments: [rating])
                }
            }
        }
    }

    @Test("An unrecognised FSRS state is refused")
    func stateIsBounded() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        await #expect(throws: (any Error).self) {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO card (uuid, front_md, back_md, fsrs_state,
                                      created_at, updated_at)
                    VALUES ('x', 'f', 'b', 9, 0, 0)
                    """)
            }
        }
    }

    /// The due index is partial, and the partiality is the point — a card awaiting approval
    /// or suspended is not work, and must not be counted as due.
    @Test("The due index covers only cards that could actually be shown")
    func dueIndexIsPartial() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let sql = try await fixture.database.read { db in
            try String.fetchOne(db, sql: """
                SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'idx_card_due'
                """)
        }
        let definition = try #require(sql)
        #expect(definition.contains("deleted_at IS NULL"))
        #expect(definition.contains("suspended = 0"))
        #expect(definition.contains("approved_at IS NOT NULL"))
    }

    /// Deleting a card takes its reviews with it; deleting a *session* must not.
    ///
    /// The review log outlives the session it happened in — a session can be purged for
    /// space and the FSRS history it produced is still the thing that makes parameter
    /// optimisation possible (`FR-SRS-08`).
    @Test("Reviews outlive their session but not their card")
    func cascades() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedCard(fixture)

        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO session (id, uuid, kind, started_at, created_at, updated_at)
                VALUES (1, 'sess', 'study', 0, 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO review (card_id, session_id, reviewed_at, rating, duration_ms,
                                    state_before, stability_before, difficulty_before,
                                    elapsed_days, stability_after, difficulty_after,
                                    scheduled_days)
                VALUES (1, 1, 0, 3, 1200, 0, 0, 0, 0, 3.1, 5.2, 3)
                """)
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            try db.execute(sql: "DELETE FROM session WHERE id = 1")
        }
        var remaining = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM review") ?? 0
        }
        #expect(remaining == 1, "the review log was destroyed with its session")

        try await fixture.database.write { db in
            try db.execute(sql: "PRAGMA foreign_keys = ON")
            try db.execute(sql: "DELETE FROM card WHERE id = 1")
        }
        remaining = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM review") ?? 0
        }
        #expect(remaining == 0, "reviews outlived the card they belong to")
    }

    private func seedCard(_ fixture: Fixtures.TestDatabase) async throws {
        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO card (id, uuid, front_md, back_md, created_at, updated_at)
                VALUES (1, 'card', 'front', 'back', 0, 0)
                """)
        }
    }
}
