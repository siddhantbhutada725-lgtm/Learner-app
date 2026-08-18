import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

/// The two rules that cannot live in the schema.
///
/// `FR-MIS-08` (a learner's categorisation is sticky) needs to compare against the row's
/// current state, and `FR-LMD-02` (no unsourced beliefs) is a cross-table condition that
/// only holds at the end of a transaction. SQLite can express neither, so both are enforced
/// in `MistakeRepository` — which means they are only as good as these tests.
@Suite("Mistake repository", .serialized)
struct MistakeRepositoryTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let mistakes: MistakeRepository
        let clock: TestClock
        func cleanUp() { fixture.cleanUp() }
    }

    private func harness() async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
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
            for attemptID in 1...4 {
                try db.execute(sql: """
                    INSERT INTO attempt (id, uuid, item_id, started_at, submitted_at,
                                         latency_ms, is_correct, score, created_at)
                    VALUES (?, ?, 1, 0, 0, 900, 0, 0, 0)
                    """, arguments: [attemptID, "a\(attemptID)"])
            }
        }
        return Harness(
            fixture: fixture,
            mistakes: MistakeRepository(
                database: fixture.database,
                undo: UndoCoordinator(database: fixture.database, clock: clock),
                events: SQLiteEventJournal(database: fixture.database),
                clock: clock),
            clock: clock)
    }

    private func mistake(attemptID: Int64, _ category: MistakeCategory,
                         _ summary: String) -> Mistake {
        Mistake(id: 0, uuid: UUID(), attemptID: attemptID, conceptID: 1, skillID: 1,
                category: category, summary: summary, classifiedBy: "qwen3:8b")
    }

    // MARK: - FR-MIS-08

    @Test("Classifying the same attempt twice revises one mistake rather than filing two")
    func classificationIsIdempotent() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        try await h.mistakes.record(mistake(attemptID: 1, .conceptual, "first reading"))
        try await h.mistakes.record(mistake(attemptID: 1, .careless, "second reading"))

        let all = try await h.mistakes.mistakes()
        #expect(all.count == 1)
        #expect(all.first?.category == .careless)
        #expect(all.first?.summary == "second reading")
    }

    @Test("A learner's recategorisation survives a later classification pass")
    func userOverrideIsSticky() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        let id = try await h.mistakes.record(mistake(attemptID: 1, .conceptual, "x"))
        try await h.mistakes.recategorise(mistakeID: id, as: .careless)

        // The classifier running again over history must not undo the correction.
        try await h.mistakes.record(mistake(attemptID: 1, .conceptual, "revised reading"))

        let all = try await h.mistakes.mistakes()
        #expect(all.first?.category == .careless)
        #expect(all.first?.userOverride == true)
        #expect(all.first?.classifiedBy == "user")
    }

    @Test("Reclassifying an overridden mistake refuses loudly rather than skipping quietly")
    func reclassifyThrowsOnOverride() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        let id = try await h.mistakes.record(mistake(attemptID: 1, .conceptual, "x"))
        try await h.mistakes.recategorise(mistakeID: id, as: .misread)

        await #expect(throws: MistakeRepository.Failure.userOverridden(.misread)) {
            try await h.mistakes.reclassify(mistakeID: id, as: .recall, by: "qwen3:8b")
        }
        // And an un-overridden one still updates.
        let other = try await h.mistakes.record(mistake(attemptID: 2, .conceptual, "y"))
        try await h.mistakes.reclassify(mistakeID: other, as: .recall, by: "qwen3:8b")
        let updated = try await h.mistakes.mistakes().first { $0.id == other }
        #expect(updated?.category == .recall)
    }

    @Test("A dismissed mistake leaves the lists but not the database")
    func dismissIsSoftAndUndoable() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        let id = try await h.mistakes.record(mistake(attemptID: 1, .conceptual, "x"))
        try await h.mistakes.dismiss(mistakeID: id)

        #expect(try await h.mistakes.mistakes().isEmpty)
        #expect(try await h.mistakes.mistakes(includeDismissed: true).count == 1)
    }

    @Test("Recent summaries feed the generator what was actually got wrong")
    func recentSummaries() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        for (index, summary) in ["oldest", "middle", "newest"].enumerated() {
            h.clock.advance(by: TimeInterval((index + 1) * 60))
            try await h.mistakes.record(
                mistake(attemptID: Int64(index + 1), .conceptual, summary))
        }
        let summaries = try await h.mistakes.recentSummaries(conceptID: 1, limit: 2)
        #expect(summaries == ["newest", "middle"])
    }

    // MARK: - Patterns

    /// Re-running clustering over the same mistakes must converge, not inflate. A counter
    /// that only goes up would make every pattern look like it were getting worse.
    @Test("Re-clustering the same mistakes does not inflate the occurrence count")
    func occurrencesConverge() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        var ids: [Int64] = []
        for attemptID in Int64(1)...3 {
            ids.append(try await h.mistakes.record(
                mistake(attemptID: attemptID, .conceptual, "confused average with worst case")))
        }
        let pattern = MistakePattern(
            id: 0, uuid: UUID(), skillID: 1, label: "average vs worst case",
            category: .conceptual, firstSeenAt: Timestamp(millis: 0),
            lastSeenAt: Timestamp(millis: 0))

        let first = try await h.mistakes.upsertPattern(pattern, memberIDs: ids)
        let second = try await h.mistakes.upsertPattern(pattern, memberIDs: ids)
        #expect(first == second)

        let patterns = try await h.mistakes.patterns()
        #expect(patterns.count == 1)
        #expect(patterns.first?.occurrences == 3)
    }

    @Test("A clustered mistake stops being offered for clustering")
    func unclusteredExcludesMembers() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        let a = try await h.mistakes.record(mistake(attemptID: 1, .conceptual, "one"))
        _ = try await h.mistakes.record(mistake(attemptID: 2, .careless, "two"))
        #expect(try await h.mistakes.unclustered().count == 2)

        try await h.mistakes.upsertPattern(
            MistakePattern(id: 0, uuid: UUID(), skillID: 1, label: "p", category: .conceptual,
                           firstSeenAt: Timestamp(millis: 0), lastSeenAt: Timestamp(millis: 0)),
            memberIDs: [a])
        #expect(try await h.mistakes.unclustered().count == 1)
    }

    // MARK: - FR-LMD-02

    @Test("A trait cannot be written without the evidence for it")
    func traitsCarryEvidence() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        let id = try await h.mistakes.upsertTrait(
            LearnerTrait(key: "prefers_analogies", value: .bool(true), confidence: 0.4,
                         source: .observed, firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(millis: 0)),
            evidence: .init(note: "asked for an analogy three sessions running", delta: 0.1))

        let evidence = try await h.mistakes.evidence(traitID: id)
        #expect(evidence.count == 1)
        #expect(evidence.first?.note == "asked for an analogy three sessions running")

        // The invariant is asserted over the *table*, not the API, so a second writer that
        // bypasses `upsertTrait` is caught too.
        let unsourced = try await h.fixture.database.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM learner_trait t
                 WHERE NOT EXISTS (SELECT 1 FROM trait_evidence e WHERE e.trait_id = t.id)
                """) ?? 0
        }
        #expect(unsourced == 0)
    }

    @Test("Updating a trait adds evidence rather than replacing it")
    func traitUpdatesAccumulateEvidence() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        func trait(_ confidence: Double) -> LearnerTrait {
            LearnerTrait(key: "peak_hour", value: .int(21), confidence: confidence,
                         source: .observed, firstSeenAt: Timestamp(millis: 0),
                         updatedAt: Timestamp(millis: 0))
        }
        let id = try await h.mistakes.upsertTrait(
            trait(0.3), evidence: .init(note: "two late sessions scored well", delta: 0.1))
        let again = try await h.mistakes.upsertTrait(
            trait(0.5), evidence: .init(note: "a third one did too", delta: 0.2))

        #expect(id == again)
        #expect(try await h.mistakes.evidence(traitID: id).count == 2)

        let stored = try await h.mistakes.traits().first { $0.id == id }
        #expect(stored?.confidence == 0.5)
        #expect(stored?.evidenceCount == 2)
        #expect(stored?.value == .int(21))
    }

    @Test("The same trait key means different things in different scopes")
    func traitScoping() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        for (scope, value) in [("global", 21), ("skill:dsa", 9)] {
            try await h.mistakes.upsertTrait(
                LearnerTrait(key: "peak_hour", scope: scope, value: .int(Int64(value)),
                             source: .observed, firstSeenAt: Timestamp(millis: 0),
                             updatedAt: Timestamp(millis: 0)),
                evidence: .init(note: "measured", delta: 0.1))
        }
        #expect(try await h.mistakes.traits().count == 2)
        #expect(try await h.mistakes.traits(scope: "skill:dsa").first?.value == .int(9))
    }
}
