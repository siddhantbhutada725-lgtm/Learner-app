import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

@Suite("Schema v005")
struct V005MigrationTests {

    @Test("v005 adds the session and item tables")
    func addsTables() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }

        let tables = try await fixture.database.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type = 'table'")
        }
        for expected in ["session", "session_segment", "session_checkpoint", "item",
                         "item_option", "item_concept", "item_test", "attempt"] {
            #expect(tables.contains(expected))
        }
    }

    @Test("A v004 database migrates forward, and plan_item finally gets its session_id")
    func migratesFromV004() async throws {
        var migrator = DatabaseMigrator()
        V001Foundation.register(in: &migrator)
        V002Knowledge.register(in: &migrator)
        V003AI.register(in: &migrator)
        V004Planning.register(in: &migrator)

        let dir = URL.temporaryDirectory.appending(path: "praxis-v004-\(UUID().uuidString)")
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
                INSERT INTO roadmap (id, skill_id, created_at) VALUES (1, 1, 0)
                """)
            try db.execute(sql: """
                INSERT INTO plan_day (id, roadmap_id, date_key) VALUES (1, 1, 20260101)
                """)
            try db.execute(sql: """
                INSERT INTO plan_item (id, plan_day_id, kind) VALUES (1, 1, 'learn')
                """)
        }
        try await old.checkpoint()

        let migrated = try AppDatabase(url: dir.appending(path: "praxis.sqlite"),
                                       migrator: AppMigrator.current)
        #expect(try await migrated.integrityCheck().isOK)

        // ADR-022 deferred this column because declaring a foreign key to a table that did
        // not exist would fail at the first insert. `session` exists now.
        try await migrated.write { db in
            try db.execute(sql: """
                INSERT INTO session (id, uuid, skill_id, kind, started_at, created_at, updated_at)
                VALUES (1, 'sess', 1, 'study', 0, 0, 0)
                """)
            try db.execute(sql: "UPDATE plan_item SET session_id = 1 WHERE id = 1")
        }
        let linked = try await migrated.read { db in
            try Int64.fetchOne(db, sql: "SELECT session_id FROM plan_item WHERE id = 1")
        }
        #expect(linked == 1)
    }

    @Test("A score outside 0...1 is refused")
    func scoreConstraint() async throws {
        let fixture = try Fixtures.TestDatabase.make()
        defer { fixture.cleanUp() }
        try await seed(fixture.database)

        try await fixture.database.write { db in
            // NULL is legal and meaningful: not yet graded.
            try db.execute(sql: """
                INSERT INTO attempt (uuid, item_id, started_at, submitted_at, latency_ms, created_at)
                VALUES ('a1', 1, 0, 0, 100, 0)
                """)
            #expect(throws: (any Error).self) {
                try db.execute(sql: """
                    INSERT INTO attempt (uuid, item_id, started_at, submitted_at, latency_ms,
                                         score, created_at)
                    VALUES ('a2', 1, 0, 0, 100, 1.5, 0)
                    """)
            }
        }
    }

    private func seed(_ database: AppDatabase) async throws {
        try await database.write { db in
            let domainID = try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM domain")!
            try db.execute(sql: """
                INSERT INTO skill (id, uuid, domain_id, name, created_at, updated_at)
                VALUES (1, 's', ?, 'DSA', 0, 0)
                """, arguments: [domainID])
            try db.execute(sql: """
                INSERT INTO item (id, uuid, skill_id, kind, difficulty_band, prompt_md,
                                  origin, content_hash, created_at, updated_at)
                VALUES (1, 'i1', 1, 'mcq', 'medium', 'q', 'ai', 'h1', 0, 0)
                """)
        }
    }
}

@Suite("SessionRepository")
struct SessionRepositoryTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let sessions: SessionRepository
        let items: ItemRepository
        let clock: TestClock
        let skillID: Int64
        let conceptIDs: [Int64]
        func cleanUp() { fixture.cleanUp() }
    }

    private func harness() async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = Fixtures.clock()
        let undo = UndoCoordinator(database: fixture.database, clock: clock)
        let events = SQLiteEventJournal(database: fixture.database)
        let knowledge = KnowledgeRepository(database: fixture.database, undo: undo,
                                            events: events, clock: clock)
        let domains = try await knowledge.domains()
        let skillID = try await knowledge.createSkill(domainID: domains[0].id, name: "DSA")

        var conceptIDs: [Int64] = []
        for name in ["Arrays", "Sorting", "Hashing"] {
            conceptIDs.append(try await knowledge.createConcept(skillID: skillID, name: name))
        }

        return Harness(
            fixture: fixture,
            sessions: SessionRepository(database: fixture.database, undo: undo,
                                        events: events, clock: clock),
            items: ItemRepository(database: fixture.database, undo: undo, clock: clock),
            clock: clock, skillID: skillID, conceptIDs: conceptIDs)
    }

    private func plan(_ harness: Harness, minutes: Int = 25) -> SessionPlan {
        SessionPlan(
            kind: .study, skillID: harness.skillID, plannedMinutes: minutes,
            segments: [
                PlannedSegment(kind: .learn, sortOrder: 0,
                               conceptID: harness.conceptIDs[0], estimatedMinutes: 4),
                PlannedSegment(kind: .practice, sortOrder: 1, estimatedMinutes: 15,
                               items: [PlannedItem(conceptID: harness.conceptIDs[0],
                                                   band: .medium, targetRating: 1100,
                                                   purpose: .practice)]),
                PlannedSegment(kind: .recap, sortOrder: 2, estimatedMinutes: 2),
            ],
            concepts: harness.conceptIDs, rationale: "because")
    }

    private func draft(_ harness: Harness, prompt: String = "What is an array?",
                       rating: Double = 1100, seed: String? = nil,
                       verification: VerificationStatus = .crossModel) -> ItemRepository.Draft {
        ItemRepository.Draft(
            item: Item(id: 0, uuid: UUID(), skillID: harness.skillID, kind: .mcq,
                       difficulty: .medium, eloRating: rating, prompt: prompt,
                       generationSeed: seed, verification: verification),
            options: [ItemOption(sortOrder: 0, body: "A", isCorrect: true),
                      ItemOption(sortOrder: 1, body: "B")],
            conceptIDs: [harness.conceptIDs[0]])
    }

    // MARK: - Lifecycle

    @Test("Beginning a session writes its segments and an initial checkpoint")
    func begin() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))

        #expect(running.segments.count == 3)
        #expect(running.segments.map(\.kind) == [.learn, .practice, .recap])
        #expect(running.session.state == .active)
        #expect(running.checkpoint?.segmentIndex == 0)
        #expect(running.resumeIndex == 0)
    }

    @Test("Pause and resume round-trip")
    func pauseResume() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))

        try await h.sessions.pause(sessionID: running.session.id)
        let paused = try await h.sessions.running(id: running.session.id)
        #expect(paused?.session.state == .paused)
        #expect(paused?.session.pausedAt != nil)

        let resumed = try await h.sessions.resume(sessionID: running.session.id)
        #expect(resumed.session.state == .active)
        #expect(resumed.session.pausedAt == nil)
    }

    @Test("A session paused past 24 hours expires instead of resuming")
    func expiresAfterWindow() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        try await h.sessions.pause(sessionID: running.session.id)

        h.clock.advance(by: 25 * 3600)
        await #expect(throws: (any Error).self) {
            try await h.sessions.resume(sessionID: running.session.id)
        }
        // FR-SES-09: closed with partial credit, never discarded — the work happened.
        let after = try await h.sessions.running(id: running.session.id)
        #expect(after?.session.state == .expired)
        #expect(after?.session.endedAt != nil)
    }

    @Test("Stale sessions are swept at launch")
    func sweepStale() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        try await h.sessions.pause(sessionID: running.session.id)

        #expect(try await h.sessions.expireStaleSessions() == 0)
        h.clock.advance(by: 25 * 3600)
        #expect(try await h.sessions.expireStaleSessions() == 1)
        // The UI must never offer to resume something that should already have expired.
        #expect(try await h.sessions.resumable() == nil)
    }

    // MARK: - FR-SES-03 / FR-SES-04

    @Test("A checkpoint restores position, item, and what was typed")
    func checkpointRestores() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        let itemID = try await h.items.insert([draft(h)]).first!

        try await h.sessions.checkpoint(.init(
            segmentIndex: 1, itemID: itemID, draftAnswer: "half a sentence so f",
            elapsedSeconds: 240, focusSeconds: 200,
            at: Timestamp(h.clock.now)), sessionID: running.session.id)

        // What relaunch after a kill -9 actually does.
        let restored = try await h.sessions.resumable(skillID: h.skillID)
        let checkpoint = try #require(restored?.checkpoint)

        #expect(restored?.resumeIndex == 1)
        #expect(checkpoint.itemID == itemID)
        // The difference between losing a keystroke and losing a paragraph.
        #expect(checkpoint.draftAnswer == "half a sentence so f")
        #expect(checkpoint.elapsedSeconds == 240)
        #expect(restored?.session.focusSeconds == 200)
    }

    @Test("Checkpointing overwrites in place rather than accumulating")
    func checkpointIsSingleRow() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))

        for index in 1...20 {
            try await h.sessions.checkpoint(
                .init(segmentIndex: index % 3, elapsedSeconds: index * 10,
                      at: Timestamp(h.clock.now)),
                sessionID: running.session.id)
        }
        let rows = try await h.fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM session_checkpoint") ?? 0
        }
        // A 10-second heartbeat over a 25-minute session is 150 writes. Bounded, or the
        // table grows without limit for no benefit.
        #expect(rows == 1)
    }

    @Test("Resume lands on the first unfinished segment when there is no checkpoint")
    func resumeWithoutCheckpoint() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))

        try await h.sessions.setSegmentState(.done, sessionID: running.session.id, sortOrder: 0)
        try await h.fixture.database.write { db in
            try db.execute(sql: "DELETE FROM session_checkpoint WHERE session_id = ?",
                           arguments: [running.session.id])
        }
        let reloaded = try await h.sessions.running(id: running.session.id)
        #expect(reloaded?.resumeIndex == 1)
    }

    // MARK: - Attempts

    @Test("An attempt moves the session tally and the item's shown count together")
    func attemptUpdatesCounters() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        let itemID = try await h.items.insert([draft(h)]).first!

        for correct in [true, true, false] {
            try await h.sessions.record(Attempt(
                uuid: UUID(), itemID: itemID, startedAt: Timestamp(h.clock.now),
                submittedAt: Timestamp(h.clock.now), latencyMS: 5_000,
                isCorrect: correct, score: correct ? 1 : 0, gradingMethod: .exact),
                sessionID: running.session.id)
        }

        let after = try await h.sessions.running(id: running.session.id)
        #expect(after?.session.itemsAttempted == 3)
        #expect(after?.session.itemsCorrect == 2)
        #expect(abs((after?.session.accuracy ?? 0) - 2.0 / 3) < 1e-9)

        let item = try await h.items.load(id: itemID)
        #expect(item?.item.timesShown == 3)
        #expect(item?.item.lastShownAt != nil)
    }

    @Test("An ungraded attempt is stored but not counted until it is graded")
    func lateGrading() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        let itemID = try await h.items.insert([draft(h)]).first!

        // Free text advances the UI optimistically and is scored afterwards.
        let attemptID = try await h.sessions.record(Attempt(
            uuid: UUID(), itemID: itemID, startedAt: Timestamp(h.clock.now),
            submittedAt: Timestamp(h.clock.now), latencyMS: 20_000,
            responseText: "an essay"), sessionID: running.session.id)

        var after = try await h.sessions.running(id: running.session.id)
        #expect(after?.session.itemsAttempted == 0)

        try await h.sessions.grade(attemptID: attemptID, score: 0.8, isCorrect: true,
                                   method: .rubricAI, model: "qwen3:8b",
                                   feedback: "good, but…", sessionID: running.session.id)

        after = try await h.sessions.running(id: running.session.id)
        #expect(after?.session.itemsAttempted == 1)
        #expect(after?.session.itemsCorrect == 1)

        let stored = try await h.sessions.attempts(sessionID: running.session.id).first
        #expect(stored?.score == 0.8)
        #expect(stored?.feedback == "good, but…")
    }

    @Test("Re-grading a disputed attempt does not double-count it")
    func disputeDoesNotDoubleCount() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        let itemID = try await h.items.insert([draft(h)]).first!

        let attemptID = try await h.sessions.record(Attempt(
            uuid: UUID(), itemID: itemID, startedAt: Timestamp(h.clock.now),
            submittedAt: Timestamp(h.clock.now), latencyMS: 9_000,
            isCorrect: false, score: 0, gradingMethod: .rubricAI),
            sessionID: running.session.id)

        // FR-ITM-08: the dispute re-grades at a higher tier and the learner wins.
        try await h.sessions.grade(attemptID: attemptID, score: 1, isCorrect: true,
                                   method: .rubricAI, model: "better-model",
                                   feedback: "on reflection, correct", wasDisputed: true,
                                   sessionID: running.session.id)

        let after = try await h.sessions.running(id: running.session.id)
        #expect(after?.session.itemsAttempted == 1)
        let stored = try await h.sessions.attempts(sessionID: running.session.id).first
        #expect(stored?.wasDisputed == true)
        #expect(stored?.score == 1)
    }

    @Test("Recent concepts come back for the planner")
    func recentConcepts() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        let itemID = try await h.items.insert([draft(h)]).first!

        try await h.sessions.record(Attempt(
            uuid: UUID(), itemID: itemID, startedAt: Timestamp(h.clock.now),
            submittedAt: Timestamp(h.clock.now), latencyMS: 5_000,
            isCorrect: true, score: 1), sessionID: running.session.id)

        let recent = try await h.sessions.recentConcepts(
            skillID: h.skillID, since: h.clock.now.addingTimeInterval(-3600))
        #expect(recent == [h.conceptIDs[0]])
    }

    @Test("The lifecycle is journalled")
    func journalsEvents() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let running = try await h.sessions.begin(plan(h))
        try await h.sessions.pause(sessionID: running.session.id)
        _ = try await h.sessions.resume(sessionID: running.session.id)
        try await h.sessions.close(sessionID: running.session.id, state: .completed,
                                   recap: "done")

        let kinds = try await h.fixture.database.read { db in
            try String.fetchAll(db, sql: "SELECT kind FROM event ORDER BY id")
        }
        for expected in ["session_started", "session_paused", "session_resumed", "session_ended"] {
            #expect(kinds.contains(expected))
        }
    }
}

@Suite("ItemRepository")
struct ItemRepositoryTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let items: ItemRepository
        let clock: TestClock
        let skillID: Int64
        let conceptIDs: [Int64]
        func cleanUp() { fixture.cleanUp() }
    }

    private func harness() async throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = Fixtures.clock()
        let undo = UndoCoordinator(database: fixture.database, clock: clock)
        let events = SQLiteEventJournal(database: fixture.database)
        let knowledge = KnowledgeRepository(database: fixture.database, undo: undo,
                                            events: events, clock: clock)
        let domains = try await knowledge.domains()
        let skillID = try await knowledge.createSkill(domainID: domains[0].id, name: "DSA")
        var conceptIDs: [Int64] = []
        for name in ["Arrays", "Sorting"] {
            conceptIDs.append(try await knowledge.createConcept(skillID: skillID, name: name))
        }
        return Harness(fixture: fixture,
                       items: ItemRepository(database: fixture.database, undo: undo,
                                             clock: clock),
                       clock: clock, skillID: skillID, conceptIDs: conceptIDs)
    }

    private func draft(_ h: Harness, prompt: String, rating: Double = 1200,
                       seed: String? = nil, concept: Int = 0,
                       verification: VerificationStatus = .crossModel,
                       band: DifficultyBand = .medium) -> ItemRepository.Draft {
        ItemRepository.Draft(
            item: Item(id: 0, uuid: UUID(), skillID: h.skillID, kind: .mcq,
                       difficulty: band, eloRating: rating, prompt: prompt,
                       generationSeed: seed, verification: verification),
            options: [ItemOption(sortOrder: 0, body: "yes", isCorrect: true),
                      ItemOption(sortOrder: 1, body: "no")],
            conceptIDs: [h.conceptIDs[concept]])
    }

    // MARK: - FR-ITM-10

    @Test("The same generation seed never produces a second copy")
    func seedIsIdempotent() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        let first = try await h.items.insert([draft(h, prompt: "Q1", seed: "concept1-medium-7")])
        // A retry after a timeout: same request, different wording on the way back.
        let second = try await h.items.insert([draft(h, prompt: "Q1 reworded",
                                                     seed: "concept1-medium-7")])
        #expect(first.count == 1)
        #expect(second.isEmpty)
    }

    @Test("Identical content is deduplicated even without a seed")
    func contentHashDedupes() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        #expect(try await h.items.insert([draft(h, prompt: "What is O(1)?")]).count == 1)
        #expect(try await h.items.insert([draft(h, prompt: "what is o(1)?  ")]).isEmpty)
    }

    @Test("Option bodies are part of an item's identity")
    func hashIncludesOptions() async throws {
        // Two MCQs can share a stem and test entirely different things.
        let a = ItemRepository.contentHash(prompt: "Which is true?", options: ["x", "y"])
        let b = ItemRepository.contentHash(prompt: "Which is true?", options: ["p", "q"])
        #expect(a != b)
        // Option order is presentation, not identity.
        #expect(ItemRepository.contentHash(prompt: "Q", options: ["x", "y"])
                == ItemRepository.contentHash(prompt: "Q", options: ["y", "x"]))
    }

    // MARK: - Selection

    @Test("Selection prefers a verified item over a better-targeted unverified one")
    func verifiedWins() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await h.items.insert([
            draft(h, prompt: "perfectly targeted", rating: 1100, verification: .unverified),
            draft(h, prompt: "slightly off", rating: 1160, verification: .crossModel),
        ])

        let planned = PlannedItem(conceptID: h.conceptIDs[0], band: .medium,
                                  targetRating: 1100, purpose: .practice)
        let chosen = try await h.items.select(for: planned, skillID: h.skillID)

        // An unverified item cannot move mastery (FR-ITM-05), so a session built from them
        // feels productive while measuring nothing.
        #expect(chosen?.item.prompt == "slightly off")
    }

    @Test("Among equals, the closest to the target rating wins")
    func closestRatingWins() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await h.items.insert([
            draft(h, prompt: "too easy", rating: 800),
            draft(h, prompt: "just right", rating: 1180),
            draft(h, prompt: "too hard", rating: 1700),
        ])

        let planned = PlannedItem(conceptID: h.conceptIDs[0], band: .medium,
                                  targetRating: 1200, purpose: .practice)
        #expect(try await h.items.select(for: planned, skillID: h.skillID)?.item.prompt
                == "just right")
    }

    @Test("An item shown recently is not offered again")
    func respectsNoRepeatWindow() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let itemID = try await h.items.insert([draft(h, prompt: "Q")]).first!

        try await h.fixture.database.write { db in
            try db.execute(sql: "UPDATE item SET last_shown_at = ? WHERE id = ?",
                           arguments: [Timestamp(h.clock.now).millis, itemID])
        }
        let planned = PlannedItem(conceptID: h.conceptIDs[0], band: .medium,
                                  targetRating: 1200, purpose: .practice)

        #expect(try await h.items.select(for: planned, skillID: h.skillID) == nil)
        h.clock.advance(days: 15)
        #expect(try await h.items.select(for: planned, skillID: h.skillID) != nil)
    }

    @Test("Rejected items are never offered")
    func rejectedIsExcluded() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await h.items.insert([draft(h, prompt: "bad", verification: .rejected)])

        let planned = PlannedItem(conceptID: h.conceptIDs[0], band: .medium,
                                  targetRating: 1200, purpose: .practice)
        #expect(try await h.items.select(for: planned, skillID: h.skillID) == nil)
    }

    @Test("Explicit exclusions are honoured, so one session never repeats an item")
    func excludesWithinSession() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let ids = try await h.items.insert([
            draft(h, prompt: "A", rating: 1200), draft(h, prompt: "B", rating: 1205),
        ])
        let planned = PlannedItem(conceptID: h.conceptIDs[0], band: .medium,
                                  targetRating: 1200, purpose: .practice)

        let first = try #require(try await h.items.select(for: planned, skillID: h.skillID))
        let second = try await h.items.select(for: planned, skillID: h.skillID,
                                              excluding: [first.id])
        #expect(second != nil)
        #expect(second?.id != first.id)
        _ = ids
    }

    @Test("Pool depth answers whether generation is needed")
    func poolDepth() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await h.items.insert([
            draft(h, prompt: "A", verification: .crossModel),
            draft(h, prompt: "B", verification: .unverified),
        ])

        #expect(try await h.items.poolDepth(conceptID: h.conceptIDs[0], band: .medium) == 2)
        #expect(try await h.items.poolDepth(conceptID: h.conceptIDs[0], band: .medium,
                                            verifiedOnly: true) == 1)
        #expect(try await h.items.poolDepth(conceptID: h.conceptIDs[1], band: .medium) == 0)
    }

    @Test("Items load with their options, tests, and concepts")
    func loadsFully() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let coding = ItemRepository.Draft(
            item: Item(id: 0, uuid: UUID(), skillID: h.skillID, kind: .coding,
                       difficulty: .hard, prompt: "reverse a list", language: "python"),
            tests: [ItemTest(sortOrder: 0, input: "[1,2]", expected: "[2,1]"),
                    ItemTest(sortOrder: 1, input: "[]", expected: "[]", isHidden: true)],
            conceptIDs: [h.conceptIDs[0]])
        let id = try await h.items.insert([coding]).first!

        let loaded = try #require(try await h.items.load(id: id))
        #expect(loaded.item.kind == .coding)
        #expect(loaded.tests.count == 2)
        // Hidden tests run but are not shown, so a solution can't be written to the visible
        // cases alone.
        #expect(loaded.visibleTests.count == 1)
        #expect(loaded.conceptIDs == [h.conceptIDs[0]])
    }

    @Test("Verification and rating updates round-trip")
    func updates() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let id = try await h.items.insert([draft(h, prompt: "Q",
                                                 verification: .unverified)]).first!

        #expect(try await h.items.needingVerification(skillID: h.skillID).count == 1)
        try await h.items.setVerification(.executed, itemID: id, notes: "tests pass")
        try await h.items.updateRating(itemID: id, rating: 1355, attempts: 12)

        let loaded = try await h.items.load(id: id)
        #expect(loaded?.item.verification == .executed)
        #expect(loaded?.item.eloRating == 1355)
        #expect(loaded?.item.eloN == 12)
        #expect(try await h.items.needingVerification(skillID: h.skillID).isEmpty)
    }
}
