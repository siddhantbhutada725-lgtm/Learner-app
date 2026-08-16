import Testing
import Foundation
import GRDB
import LearningCore
import TestSupport
@testable import Persistence

/// Cards, approval, and the review log.
///
/// The test that matters most here is `logReplaysToTheSameState`: `card` is a projection of
/// `review`, and a projection that has quietly drifted from its log is the worst kind of
/// scheduling bug — every interval afterwards is wrong, nothing errors, and the only symptom
/// is retention slowly getting worse.
@Suite("Card repository", .serialized)
struct CardRepositoryTests {

    private struct Harness {
        let fixture: Fixtures.TestDatabase
        let cards: CardRepository
        let clock: TestClock
        func cleanUp() { fixture.cleanUp() }
    }

    private func harness() throws -> Harness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        return Harness(
            fixture: fixture,
            cards: CardRepository(
                database: fixture.database,
                undo: UndoCoordinator(database: fixture.database, clock: clock),
                events: SQLiteEventJournal(database: fixture.database),
                clock: clock),
            clock: clock)
    }

    private func card(_ front: String, conceptID: Int64? = nil) -> CardRepository.Card {
        .init(conceptID: conceptID, front: front, back: "back of \(front)")
    }

    // MARK: - Approval

    /// `FR-SRS-06`. A generated card must not enter the schedule unseen.
    @Test("New cards await approval and are not scheduled")
    func newCardsAwaitApproval() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a"), card("b")])
        #expect(ids.count == 2)

        #expect(try await h.cards.scheduleEntries().isEmpty,
                "an unapproved card reached the scheduler")
        #expect(try await h.cards.pendingApproval().count == 2)
    }

    @Test("Approving a card makes it due immediately")
    func approvalSchedules() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a")])
        try await h.cards.approve(cardIDs: ids)

        let entries = try await h.cards.scheduleEntries()
        #expect(entries.count == 1)
        #expect(entries[0].due <= h.clock.now)
        #expect(try await h.cards.pendingApproval().isEmpty)
    }

    @Test("Approving twice does not reset a card's schedule")
    func approvalIsIdempotent() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a")])
        try await h.cards.approve(cardIDs: ids)

        let scheduler = FSRS.Scheduler()
        let first = try await h.cards.cards(ids: ids)[0]
        let reviewed = scheduler.review(first.memory, rating: .easy, at: h.clock.now)
        try await h.cards.record(reviewed, cardID: ids[0], sessionID: nil, durationMS: 900)

        let dueAfterReview = try await h.cards.cards(ids: ids)[0].memory.due
        h.clock.advance(by: 60)
        try await h.cards.approve(cardIDs: ids)

        #expect(try await h.cards.cards(ids: ids)[0].memory.due == dueAfterReview,
                "re-approving rescheduled a card that was already in the rotation")
    }

    @Test("The same front for the same concept is not stored twice")
    func duplicatesAreDropped() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let concepts = try await seedConcepts(h, count: 2)

        _ = try await h.cards.insert([card("what is a hash collision?",
                                           conceptID: concepts[0])])
        let second = try await h.cards.insert([card("what is a hash collision?",
                                                    conceptID: concepts[0])])
        #expect(second.isEmpty)

        // Same front, different concept, is a different card.
        let other = try await h.cards.insert([card("what is a hash collision?",
                                                   conceptID: concepts[1])])
        #expect(other.count == 1)
    }

    private func seedConcepts(_ h: Harness, count: Int) async throws -> [Int64] {
        try await h.fixture.database.write { db in
            let domainID = try Int64.fetchOne(db, sql: "SELECT MIN(id) FROM domain")!
            try db.execute(sql: """
                INSERT INTO skill (id, uuid, domain_id, name, created_at, updated_at)
                VALUES (1, 's', ?, 'DSA', 0, 0)
                """, arguments: [domainID])
            var ids: [Int64] = []
            for index in 0..<count {
                try db.execute(sql: """
                    INSERT INTO concept (uuid, skill_id, name, created_at, updated_at)
                    VALUES (?, 1, ?, 0, 0)
                    """, arguments: ["c\(index)", "Concept \(index)"])
                ids.append(db.lastInsertedRowID)
            }
            return ids
        }
    }

    // MARK: - The log

    @Test("A review is logged with the state from before it")
    func logRecordsPriorState() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a")])
        try await h.cards.approve(cardIDs: ids)

        let scheduler = FSRS.Scheduler()
        var memory = try await h.cards.cards(ids: ids)[0].memory
        // Two reviews, so the second has a genuine "before" to record.
        for rating in [FSRS.Rating.good, .good] {
            let review = scheduler.review(memory, rating: rating, at: h.clock.now)
            try await h.cards.record(review, cardID: ids[0], sessionID: nil, durationMS: 1500)
            memory = review.memory
            h.clock.advance(by: 86_400)
        }

        let rows = try await h.fixture.database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT rating, state_before, stability_before, stability_after
                  FROM review ORDER BY id
                """).map { ($0["rating"] as Int, $0["state_before"] as Int,
                            $0["stability_before"] as Double,
                            $0["stability_after"] as Double) }
        }
        #expect(rows.count == 2)
        #expect(rows[0].0 == FSRS.Rating.good.rawValue)
        // The first review had no prior memory; the second's "before" is the first's "after".
        #expect(rows[0].2 == 0)
        #expect(abs(rows[1].2 - rows[0].3) < 1e-9,
                "the second review's before-state is not the first's after-state")
    }

    /// The invariant that makes `card` safe to denormalise at all.
    @Test("Replaying the log reproduces the card's stored state exactly")
    func logReplaysToTheSameState() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a")])
        try await h.cards.approve(cardIDs: ids)

        let scheduler = FSRS.Scheduler()
        let ratings: [FSRS.Rating] = [.good, .good, .again, .hard, .good, .easy, .good]
        var memory = try await h.cards.cards(ids: ids)[0].memory

        for rating in ratings {
            let review = scheduler.review(memory, rating: rating, at: h.clock.now)
            try await h.cards.record(review, cardID: ids[0], sessionID: nil, durationMS: 1000)
            memory = review.memory
            h.clock.set(memory.due ?? h.clock.now)
        }

        let stored = try await h.cards.cards(ids: ids)[0].memory

        // Rebuild from the log alone, the way a projection repair would have to.
        let log = try await h.fixture.database.read { db in
            try Row.fetchAll(db, sql: "SELECT rating, reviewed_at FROM review ORDER BY id")
                .map { (FSRS.Rating(rawValue: $0["rating"])!,
                        Timestamp(millis: $0["reviewed_at"] as Int64).date) }
        }
        var replayed = FSRS.Memory()
        for (rating, at) in log {
            replayed = scheduler.review(replayed, rating: rating, at: at).memory
        }

        #expect(replayed.state == stored.state)
        #expect(replayed.reps == stored.reps)
        #expect(replayed.lapses == stored.lapses)
        #expect(abs((replayed.stability ?? 0) - (stored.stability ?? 0)) < 1e-6,
                "stability drifted: replay \(replayed.stability ?? 0) vs stored \(stored.stability ?? 0)")
        #expect(abs((replayed.difficulty ?? 0) - (stored.difficulty ?? 0)) < 1e-6)
        #expect(replayed.due == stored.due)
    }

    @Test("A lapse is counted, and the card returns to relearning")
    func lapsesAreCounted() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a")])
        try await h.cards.approve(cardIDs: ids)

        let scheduler = FSRS.Scheduler()
        var memory = try await h.cards.cards(ids: ids)[0].memory
        for rating in [FSRS.Rating.easy, .again] {
            let review = scheduler.review(memory, rating: rating, at: h.clock.now)
            try await h.cards.record(review, cardID: ids[0], sessionID: nil, durationMS: 800)
            memory = review.memory
            h.clock.advance(by: 86_400)
        }

        let stored = try await h.cards.cards(ids: ids)[0]
        #expect(stored.memory.lapses == 1)
        #expect(stored.memory.state == .relearning)
    }

    // MARK: - Suspension and leeches

    @Test("Suspended and leeched cards are still returned, flagged, for the queue to route")
    func flagsReachTheQueue() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a"), card("b")])
        try await h.cards.approve(cardIDs: ids)
        try await h.cards.setSuspended(true, cardID: ids[0])
        try await h.cards.markLeech(cardID: ids[1])

        let entries = try await h.cards.scheduleEntries()
        #expect(entries.first { $0.id == ids[0] }?.isSuspended == true)
        #expect(entries.first { $0.id == ids[1] }?.isLeech == true)

        // And `ReviewQueue` acts on both, which is the point of carrying them.
        let day = ReviewQueue().today(entries, now: h.clock.now)
        #expect(day.cards.isEmpty)
        #expect(day.leeches.map(\.id) == [ids[1]])
    }

    @Test("Deleting a card is a soft delete and takes it out of the schedule")
    func deleteIsSoft() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a")])
        try await h.cards.approve(cardIDs: ids)
        try await h.cards.delete(cardID: ids[0])

        #expect(try await h.cards.scheduleEntries().isEmpty)
        let stillThere = try await h.fixture.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM card") ?? 0
        }
        #expect(stillThere == 1, "the row was hard-deleted")
    }

    @Test("The review count is the gate for parameter optimisation")
    func reviewCount() async throws {
        let h = try harness(); defer { h.cleanUp() }
        let ids = try await h.cards.insert([card("a")])
        try await h.cards.approve(cardIDs: ids)
        #expect(try await h.cards.reviewCount() == 0)

        let scheduler = FSRS.Scheduler()
        var memory = try await h.cards.cards(ids: ids)[0].memory
        for _ in 0..<3 {
            let review = scheduler.review(memory, rating: .good, at: h.clock.now)
            try await h.cards.record(review, cardID: ids[0], sessionID: nil, durationMS: 500)
            memory = review.memory
            h.clock.advance(by: 86_400)
        }
        #expect(try await h.cards.reviewCount() == 3)
    }
}
