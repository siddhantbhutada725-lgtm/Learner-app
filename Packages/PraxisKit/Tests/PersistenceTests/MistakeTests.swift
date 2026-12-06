import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Schema v007")
struct V007MigrationTests {

    @Test("v007 adds the mistake, pattern and learner-model tables")
    func addsTables() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let tables = try await fixture.database.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        #expect(tables.contains("mistake"))
        #expect(tables.contains("mistake_pattern"))
        #expect(tables.contains("learner_trait"))
        #expect(tables.contains("trait_evidence"))
        #expect(AppMigrator.currentSchemaVersion == 9)
    }

    /// `NFR-REL-05`. A real v006 database with real rows in it, migrated forward.
    @Test("A v006 database migrates forward with its session and card data intact")
    func migratesFromV006() async throws {
        var migrator = DatabaseMigrator()
        V001Foundation.register(in: &migrator)
        V002Knowledge.register(in: &migrator)
        V003AI.register(in: &migrator)
        V004Planning.register(in: &migrator)
        V005Session.register(in: &migrator)
        V006Memory.register(in: &migrator)

        let dir = URL.temporaryDirectory.appending(path: "praxis-v006-\(UUID().uuidString)")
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
            try db.execute(sql: """
                INSERT INTO attempt (id, uuid, item_id, session_id, started_at, submitted_at,
                                     latency_ms, is_correct, score, created_at)
                VALUES (1, 'a', 1, 1, 0, 0, 900, 0, 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO card (id, uuid, concept_id, item_id, front_md, back_md,
                                  created_at, updated_at)
                VALUES (1, 'card', 1, 1, 'front', 'back', 0, 0)
                """)
        }
        try await old.checkpoint()

        let migrated = try AppDatabase(url: dir.appending(path: "praxis.sqlite"),
                                       migrator: AppMigrator.current)
        #expect(try await migrated.integrityCheck().isOK)

        // The v006 rows survive, and the new tables can reference them.
        try await migrated.write { db in
            try db.execute(sql: """
                INSERT INTO mistake (id, uuid, attempt_id, concept_id, skill_id, category,
                                     summary, severity, created_at)
                VALUES (1, 'm', 1, 1, 1, 'conceptual', 'confused average with worst case', 2, 0)
                """)
        }
        let counts = try await migrated.read { db in
            [try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mistake") ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attempt") ?? 0,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM card") ?? 0]
        }
        #expect(counts == [1, 1, 1])
    }

    // MARK: - What the schema refuses

    @Test("A category outside the FR-MIS-02 taxonomy is refused")
    func categoryIsClosed() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedAttempt(fixture)

        // The taxonomy is closed by ADR and the database is the last place it can be
        // enforced. A model inventing an eighth category must fail loudly here rather than
        // widening the taxonomy by writing to it.
        await #expect(throws: (any Error).self) {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO mistake (uuid, attempt_id, category, summary, created_at)
                    VALUES ('bad', 1, 'sloppiness', 'x', 0)
                    """)
            }
        }
        for category in MistakeCategory.allCases {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO mistake (uuid, attempt_id, category, summary, created_at)
                    VALUES (?, 1, ?, 'x', 0)
                    """, arguments: ["ok-\(category.rawValue)", category.rawValue])
                try db.execute(sql: "DELETE FROM mistake")
            }
        }
    }

    @Test("Severity outside 1...3 is refused")
    func severityIsBounded() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedAttempt(fixture)

        for severity in [0, 4, -1] {
            await #expect(throws: (any Error).self) {
                try await fixture.database.write { db in
                    try db.execute(sql: """
                        INSERT INTO mistake (uuid, attempt_id, category, summary, severity,
                                             created_at)
                        VALUES ('s', 1, 'careless', 'x', ?, 0)
                        """, arguments: [severity])
                }
            }
        }
    }

    /// One interpretation per attempt. Without this a re-run classification job files a
    /// second mistake for the same wrong answer, and one bad answer becomes a pattern.
    @Test("An attempt cannot collect two mistakes")
    func oneMistakePerAttempt() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedAttempt(fixture)

        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO mistake (uuid, attempt_id, category, summary, created_at)
                VALUES ('first', 1, 'conceptual', 'x', 0)
                """)
        }
        await #expect(throws: (any Error).self) {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO mistake (uuid, attempt_id, category, summary, created_at)
                    VALUES ('second', 1, 'careless', 'y', 0)
                    """)
            }
        }
    }

    /// A mistake is an interpretation of an attempt, so it cannot outlive it.
    @Test("Deleting an attempt takes its mistake with it")
    func mistakeCascadesWithAttempt() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedAttempt(fixture)

        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO mistake (uuid, attempt_id, concept_id, category, summary, created_at)
                VALUES ('m', 1, 1, 'conceptual', 'x', 0)
                """)
            try db.execute(sql: "DELETE FROM attempt WHERE id = 1")
        }
        let remaining = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mistake") ?? 0
        }
        #expect(remaining == 0)
    }

    /// But it *does* outlive the concept it was filed under. Deleting a concept must not
    /// quietly delete the evidence that it was being got wrong.
    @Test("Deleting a concept keeps the mistake and forgets only the link")
    func mistakeSurvivesConceptDeletion() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seedAttempt(fixture)

        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO mistake (uuid, attempt_id, concept_id, category, summary, created_at)
                VALUES ('m', 1, 1, 'conceptual', 'x', 0)
                """)
            try db.execute(sql: "DELETE FROM concept WHERE id = 1")
        }
        // `Row` is not `Sendable`, so the scalars come back rather than the row.
        let counts = try await fixture.database.read { db in
            [try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM mistake WHERE uuid = 'm'") ?? 0,
             try Int.fetchOne(db, sql: """
                 SELECT COUNT(*) FROM mistake WHERE uuid = 'm' AND concept_id IS NULL
                 """) ?? 0]
        }
        #expect(counts == [1, 1])
    }

    @Test("A trait's value must be valid JSON, and its source must be one of the four")
    func traitConstraints() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        await #expect(throws: (any Error).self) {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO learner_trait (key, value_json, source, first_seen_at, updated_at)
                    VALUES ('prefers_analogies', 'not json', 'observed', 0, 0)
                    """)
            }
        }
        await #expect(throws: (any Error).self) {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO learner_trait (key, value_json, source, first_seen_at, updated_at)
                    VALUES ('prefers_analogies', 'true', 'vibes', 0, 0)
                    """)
            }
        }
    }

    @Test("A trait is unique per key and scope, but the same key may differ by skill")
    func traitScoping() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        try await fixture.database.write { db in
            for scope in ["global", "skill:abc"] {
                try db.execute(sql: """
                    INSERT INTO learner_trait (key, scope, value_json, source,
                                               first_seen_at, updated_at)
                    VALUES ('prefers_analogies', ?, 'true', 'observed', 0, 0)
                    """, arguments: [scope])
            }
        }
        await #expect(throws: (any Error).self) {
            try await fixture.database.write { db in
                try db.execute(sql: """
                    INSERT INTO learner_trait (key, scope, value_json, source,
                                               first_seen_at, updated_at)
                    VALUES ('prefers_analogies', 'global', 'false', 'observed', 0, 0)
                    """)
            }
        }
    }

    @Test("Evidence dies with the trait it justifies")
    func evidenceCascades() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        try await fixture.database.write { db in
            try db.execute(sql: """
                INSERT INTO learner_trait (id, key, value_json, source, first_seen_at, updated_at)
                VALUES (1, 'peak_hour', '21', 'observed', 0, 0)
                """)
            try db.execute(sql: """
                INSERT INTO trait_evidence (trait_id, note, delta, at)
                VALUES (1, 'three sessions after 9pm scored above average', 0.1, 0)
                """)
            try db.execute(sql: "DELETE FROM learner_trait WHERE id = 1")
        }
        let remaining = try await fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM trait_evidence") ?? 0
        }
        #expect(remaining == 0)
    }

    // MARK: -

    private func seedAttempt(_ fixture: Fixtures.TestDatabase) async throws {
        try await fixture.database.write { db in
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
                INSERT INTO attempt (id, uuid, item_id, started_at, submitted_at,
                                     latency_ms, is_correct, score, created_at)
                VALUES (1, 'a', 1, 0, 0, 900, 0, 0, 0)
                """)
        }
    }
}
