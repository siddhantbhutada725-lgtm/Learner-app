import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import FeatureReview
@testable import AppShell

/// The review loop end to end, through the real composition root.
///
/// Same reason `SessionLoopTests` exists: every piece below is unit-tested elsewhere, and the
/// bugs that have actually shipped in this codebase were all in the wiring between them. The
/// assertions are about what reached the database.
@Suite("Review loop (integration)", .serialized)
@MainActor
struct ReviewLoopTests {

    private struct Harness {
        let environment: AppEnvironment
        let clock: TestClock
        let skillID: Int64
        let conceptID: Int64
        @MainActor func cleanUp() {
            try? FileManager.default.removeItem(at: environment.paths.root)
        }
    }

    private func harness(cards count: Int = 3) async throws -> Harness {
        let environment = try AppEnvironment.temporary()
        let clock = environment.clock as! TestClock

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                   name: "DSA")
        let conceptID = try await environment.repository.createConcept(
            skillID: skillID, name: "Hashing", summary: "about hashing")

        let ids = try await environment.cardRepository.insert((0..<count).map {
            .init(conceptID: conceptID, front: "front \($0)", back: "back \($0)")
        })
        try await environment.cardRepository.approve(cardIDs: ids)

        return Harness(environment: environment, clock: clock, skillID: skillID,
                       conceptID: conceptID)
    }

    private func reviewCount(_ h: Harness) async throws -> Int {
        try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM review") ?? 0
        }
    }

    // MARK: - The loop

    @Test("A review session runs from start to recap and logs every rating")
    func fullLoop() async throws {
        let h = try await harness(cards: 3); defer { h.cleanUp() }

        await h.environment.review.start()
        var rated = 0
        for _ in 0..<10 {
            guard let stage = h.environment.review.screen?.stage else { break }
            switch stage {
            case .asking:
                h.environment.review.reveal()
            case .rating:
                await h.environment.review.rate(.good)
                rated += 1
                h.clock.advance(by: 30)
            case .done, .allCaught, .loading:
                break
            }
            if h.environment.review.screen?.isFinished == true { break }
        }

        #expect(rated == 3)
        #expect(try await reviewCount(h) == 3)
    }

    /// `FR-SRS-07`. The log is the irreplaceable artefact; the card is a projection of it.
    @Test("Each rating is written durably with the state from before it")
    func ratingsAreLogged() async throws {
        let h = try await harness(cards: 1); defer { h.cleanUp() }

        await h.environment.review.start()
        h.environment.review.reveal()
        await h.environment.review.rate(.hard)

        let row = try await h.environment.database.read { db -> [Double] in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT rating, duration_ms, state_before, stability_after, scheduled_days
                  FROM review LIMIT 1
                """) else { return [] }
            return [Double(row["rating"] as Int), Double(row["duration_ms"] as Int),
                    Double(row["state_before"] as Int), row["stability_after"],
                    Double(row["scheduled_days"] as Int)]
        }
        try #require(row.count == 5)
        #expect(row[0] == Double(FSRS.Rating.hard.rawValue))
        #expect(row[2] == Double(FSRS.State.new.rawValue), "state_before was not the new state")
        #expect(row[3] > 0, "stability_after was never written")
    }

    @Test("The card's projected state matches what the scheduler returned")
    func cardIsUpdated() async throws {
        let h = try await harness(cards: 1); defer { h.cleanUp() }

        await h.environment.review.start()
        h.environment.review.reveal()
        await h.environment.review.rate(.easy)

        let entries = try await h.environment.cardRepository.scheduleEntries()
        try #require(entries.count == 1)
        #expect(entries[0].due > h.clock.now, "an easy rating left the card due immediately")
        #expect(entries[0].stability > 0)
    }

    @Test("With nothing due, the screen says so rather than showing an empty queue")
    func nothingDue() async throws {
        let environment = try AppEnvironment.temporary()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        await environment.review.start()
        guard case .allCaught? = environment.review.screen?.stage else {
            Issue.record("expected allCaught, got \(String(describing: environment.review.screen?.stage))")
            return
        }
    }

    @Test("Due and pending counts reflect the database")
    func counts() async throws {
        let h = try await harness(cards: 3); defer { h.cleanUp() }
        _ = try await h.environment.cardRepository.insert(
            [.init(conceptID: h.conceptID, front: "unapproved", back: "b")])

        await h.environment.review.refreshCounts()
        #expect(h.environment.review.dueCount == 3)
        #expect(h.environment.review.pendingApprovalCount == 1)
    }

    /// `FR-SRS-05`. Eight failures *from the review state* and the card leaves the drill.
    ///
    /// The qualification matters and cost this test a rewrite: a card that has never
    /// graduated cannot lapse, so failing a brand-new card forever leaves `lapses` at zero
    /// and it never becomes a leech. That is the reference implementation's behaviour —
    /// there is nothing to lapse *from* until the card has been learned once — so the card
    /// is graduated first here, the way a real leech is made.
    @Test("A card failed past the threshold becomes a leech and leaves the queue")
    func leechesAreRetired() async throws {
        let h = try await harness(cards: 1); defer { h.cleanUp() }

        // Advances to the card's real due date rather than a fixed step. A fixed step is how
        // the first version of this silently did nothing: after `.easy` the card was days
        // out, so every later `start()` found nothing due and the rating never happened —
        // and the test failed reporting zero lapses, which looked like a scheduler bug.
        // Returns false once nothing is due — which is the *expected* end state here, because
        // a card that has become a leech is pulled out of the queue on purpose.
        @discardableResult
        func rate(_ rating: FSRS.Rating) async throws -> Bool {
            if let due = try await h.environment.cardRepository.scheduleEntries().first?.due,
               due > h.clock.now {
                h.clock.set(due)
            }
            await h.environment.review.start()
            guard case .asking? = h.environment.review.screen?.stage else { return false }
            h.environment.review.reveal()
            await h.environment.review.rate(rating)
            return true
        }

        // Graduate it, then fail it repeatedly — each failure from `review` is one lapse —
        // until the queue stops offering it, which is the behaviour under test.
        try await rate(.easy)
        for _ in 0..<15 {
            guard try await rate(.again) else { break }   // lapse: review → relearning
            guard try await rate(.good) else { break }    // out of relearning, ready to lapse
        }

        let state = try await h.environment.database.read { db -> [Int] in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT lapses, is_leech FROM card LIMIT 1
                """) else { return [] }
            return [row["lapses"], row["is_leech"]]
        }
        try #require(state.count == 2)
        #expect(state[0] >= 8, "only \(state[0]) lapses were counted")
        #expect(state[1] == 1, "a card with \(state[0]) lapses was never marked a leech")

        await h.environment.review.start()
        guard case .allCaught? = h.environment.review.screen?.stage else {
            Issue.record("a leech was still being drilled")
            return
        }
    }

    /// `docs/01 § 5.7`: with no network, a session still runs from pre-provisioned items and
    /// everything can be reviewed.
    ///
    /// Met by construction rather than by a feature — no provider is configured in this
    /// environment at all, which is a stricter condition than airplane mode, since a local
    /// Ollama would still answer on loopback with the network down. Written out explicitly
    /// because "covered incidentally by other tests" is a coverage claim that quietly stops
    /// being true.
    @Test("With no model reachable at all, sessions and reviews still run")
    func worksWithNoModelReachable() async throws {
        let h = try await harness(cards: 3); defer { h.cleanUp() }

        // Nothing configured: `ai.catalogue` is empty, so every capability refuses.
        #expect(await h.environment.ai.catalogue.models().isEmpty)

        // Reviewing needs no model on any path.
        await h.environment.review.start()
        var rated = 0
        for _ in 0..<10 {
            guard case .asking? = h.environment.review.screen?.stage else { break }
            h.environment.review.reveal()
            await h.environment.review.rate(.good)
            rated += 1
        }
        #expect(rated == 3, "review stalled without a model")
        #expect(try await reviewCount(h) == 3)

        // And a session runs from items already in the pool. Multiple choice grades locally.
        try await h.environment.itemRepository.insert((0..<6).map { index in
            ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: h.skillID, kind: .mcq,
                           difficulty: .medium, eloRating: 1100,
                           prompt: "Offline Q\(index)", verification: .crossModel),
                options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                          ItemOption(sortOrder: 1, body: "wrong")],
                conceptIDs: [h.conceptID])
        })

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        var answered = 0
        for _ in 0..<40 {
            guard let stage = h.environment.session.screen?.stage else { break }
            if case .recap = stage { break }
            if case .unavailable = stage { break }
            if case .question(let question) = stage {
                await h.environment.session.answer(
                    option: question.options.first { $0.body == "right" }?.id, text: nil)
                answered += 1
            } else {
                await h.environment.session.advance()
            }
            h.clock.advance(by: 20)
        }
        #expect(answered > 0, "no question was asked with a stocked pool and no model")

        let attempts = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attempt") ?? 0
        }
        #expect(attempts == answered, "answers were not recorded offline")
    }

    // MARK: - The generation callback

    /// **The wiring assertion.** `CardGenerator` had no production caller when it was
    /// written; this is what makes sure it acquired one and keeps it.
    @Test("Finishing a session asks for cards from the concepts it covered")
    func sessionCompletionTriggersGeneration() async throws {
        let h = try await harness(cards: 0); defer { h.cleanUp() }

        var captured: [Int64] = []
        var capturedSkill = ""
        h.environment.session.onSessionCompleted = { concepts, skillName in
            captured = concepts
            capturedSkill = skillName
        }

        var drafts: [ItemRepository.Draft] = []
        for index in 0..<6 {
            drafts.append(ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: h.skillID, kind: .mcq,
                           difficulty: .medium, eloRating: 1100,
                           prompt: "Q\(index)", verification: .crossModel),
                options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                          ItemOption(sortOrder: 1, body: "wrong")],
                conceptIDs: [h.conceptID]))
        }
        try await h.environment.itemRepository.insert(drafts)

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        for _ in 0..<40 {
            guard let stage = h.environment.session.screen?.stage else { break }
            if case .recap = stage { break }
            if case .unavailable = stage { break }
            if case .question(let question) = stage {
                await h.environment.session.answer(
                    option: question.options.first { $0.body == "right" }?.id, text: nil)
            } else {
                await h.environment.session.advance()
            }
            h.clock.advance(by: 20)
        }

        // Generation is fire-and-forget so the recap is not blocked on a local model; the
        // test has to wait for what the app deliberately does not.
        await h.environment.session.awaitCardGeneration()

        #expect(captured.contains(h.conceptID),
                "the session finished without asking for cards — generation has no caller")
        #expect(capturedSkill == "DSA")
    }

    /// `FR-SES-08` / `FR-SRS-06`. The queue is in the recap, and it has to actually work
    /// there — a card that is never approved never enters the schedule, so a generator with
    /// no reachable approval step is a generator that might as well not run.
    @Test("The recap offers the session's new cards, and keeping one schedules it")
    func recapApprovalQueue() async throws {
        let h = try await harness(cards: 0); defer { h.cleanUp() }

        // Stand in for the model: the callback is what the composition root wires to
        // generation, so replacing it tests the recap rather than `qwen3:8b`'s mood.
        h.environment.session.onSessionCompleted = { concepts, _ in
            _ = try? await h.environment.cardRepository.insert(concepts.map {
                .init(conceptID: $0, front: "card for \($0)", back: "back")
            })
        }

        var drafts: [ItemRepository.Draft] = []
        for index in 0..<6 {
            drafts.append(ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: h.skillID, kind: .mcq,
                           difficulty: .medium, eloRating: 1100,
                           prompt: "Q\(index)", verification: .crossModel),
                options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                          ItemOption(sortOrder: 1, body: "wrong")],
                conceptIDs: [h.conceptID]))
        }
        try await h.environment.itemRepository.insert(drafts)

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        for _ in 0..<40 {
            guard let stage = h.environment.session.screen?.stage else { break }
            if case .recap = stage { break }
            if case .unavailable = stage { break }
            if case .question(let question) = stage {
                await h.environment.session.answer(
                    option: question.options.first { $0.body == "right" }?.id, text: nil)
            } else {
                await h.environment.session.advance()
            }
            h.clock.advance(by: 20)
        }
        await h.environment.session.awaitCardGeneration()

        guard case .recap(let recap)? = h.environment.session.screen?.stage else {
            Issue.record("session did not reach the recap"); return
        }
        #expect(!recap.isGeneratingCards)
        let card = try #require(recap.cards.first, "the recap offered no cards to approve")

        // Nothing is scheduled until the user says so.
        #expect(try await h.environment.cardRepository.scheduleEntries().isEmpty)

        await h.environment.session.approveCard(card.id, keep: true)
        #expect(try await h.environment.cardRepository.scheduleEntries().count == 1,
                "keeping a card did not put it into the schedule")

        // And it leaves the recap's queue, so it cannot be approved twice.
        guard case .recap(let after)? = h.environment.session.screen?.stage else { return }
        #expect(!after.cards.contains { $0.id == card.id })
    }

    @Test("Discarding a card from the recap removes it entirely")
    func recapDiscard() async throws {
        let h = try await harness(cards: 0); defer { h.cleanUp() }
        let ids = try await h.environment.cardRepository.insert(
            [.init(conceptID: h.conceptID, front: "unwanted", back: "b")])

        await h.environment.review.reject(cardID: ids[0])
        #expect(await h.environment.review.pendingCards().isEmpty)
        #expect(try await h.environment.cardRepository.scheduleEntries().isEmpty)
    }

    @Test("Approving a card lets it into the schedule; rejecting removes it")
    func approvalFlow() async throws {
        let h = try await harness(cards: 0); defer { h.cleanUp() }
        let ids = try await h.environment.cardRepository.insert([
            .init(conceptID: h.conceptID, front: "keep", back: "b"),
            .init(conceptID: h.conceptID, front: "drop", back: "b"),
        ])

        await h.environment.review.approve(cardIDs: [ids[0]])
        await h.environment.review.reject(cardID: ids[1])
        await h.environment.review.refreshCounts()

        #expect(h.environment.review.dueCount == 1)
        #expect(h.environment.review.pendingApprovalCount == 0)
        #expect(await h.environment.review.pendingCards().isEmpty)
    }
}
