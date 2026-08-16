import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import FeatureSession
@testable import AppShell

/// The learner's verdict on an item, and what it unlocks (`docs/08 § 7`, `FR-ITM-05`).
///
/// **This suite exists because of what the first real session recorded**: six attempts, and
/// `concept_mastery` empty. Nothing was broken — every generated MCQ is `unverified`,
/// `FR-ITM-05` correctly refuses to let those move mastery, and `verify_item` floors at the
/// free-cloud tier and defers rather than letting the generator's own family mark its own
/// homework. On a local-only setup the learner *is* the verifier, and that path did not
/// exist. So the assertion that matters is the last one: after confirmation, studying
/// actually moves θ.
@Suite("Item verification", .serialized)
@MainActor
struct ItemVerificationTests {

    private struct Harness {
        let environment: AppEnvironment
        let clock: TestClock
        let skillID: Int64
        let conceptID: Int64
        @MainActor func cleanUp() {
            try? FileManager.default.removeItem(at: environment.paths.root)
        }
    }

    private func harness(verification: VerificationStatus = .unverified,
                         items count: Int = 8) async throws -> Harness {
        let environment = try AppEnvironment.temporary()
        let clock = environment.clock as! TestClock

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                   name: "DSA")
        let conceptID = try await environment.repository.createConcept(
            skillID: skillID, name: "Arrays", summary: "about arrays")

        let drafts = (0..<count).map { index in
            ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: skillID, kind: .mcq,
                           difficulty: .medium, eloRating: 1100 + Double(index),
                           prompt: "Q\(index)", verification: verification),
                options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                          ItemOption(sortOrder: 1, body: "wrong")],
                conceptIDs: [conceptID])
        }
        try await environment.itemRepository.insert(drafts)

        return Harness(environment: environment, clock: clock, skillID: skillID,
                       conceptID: conceptID)
    }

    /// Answers the current question correctly, leaving the loop on the feedback stage.
    private func answerOne(_ h: Harness) async {
        for _ in 0..<20 {
            guard let stage = h.environment.session.screen?.stage else { return }
            if case .question(let question) = stage {
                await h.environment.session.answer(
                    option: question.options.first { $0.body == "right" }?.id, text: nil)
                return
            }
            if case .recap = stage { return }
            if case .unavailable = stage { return }
            await h.environment.session.advance()
        }
    }

    private func verifications(_ h: Harness) async throws -> [String] {
        try await h.environment.database.read { db in
            try String.fetchAll(db, sql: "SELECT verification FROM item ORDER BY id")
        }
    }

    // MARK: - The prompt

    @Test("An unverified item asks the learner whether it was sound")
    func promptAppearsForUnverified() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await answerOne(h)

        guard case .feedback(let feedback)? = h.environment.session.screen?.stage else {
            Issue.record("expected feedback"); return
        }
        #expect(feedback.verification != nil,
                "an unverified item did not offer the only route it has to being verified")
    }

    /// Asking on every card would train people to click past it.
    @Test("A verified item does not ask")
    func promptHiddenForVerified() async throws {
        let h = try await harness(verification: .crossModel); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await answerOne(h)

        guard case .feedback(let feedback)? = h.environment.session.screen?.stage else {
            Issue.record("expected feedback"); return
        }
        #expect(feedback.verification == nil)
    }

    // MARK: - The verdict

    @Test("Confirming promotes the item to user_confirmed")
    func confirmPromotes() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await answerOne(h)
        await h.environment.session.confirmItem(isSound: true)

        let statuses = try await verifications(h)
        #expect(statuses.contains(VerificationStatus.userConfirmed.rawValue),
                "nothing was promoted: \(statuses)")
    }

    @Test("Rejecting marks the item rejected and it is never shown again")
    func rejectRetiresTheItem() async throws {
        let h = try await harness(items: 2); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await answerOne(h)
        await h.environment.session.confirmItem(isSound: false)

        let rejected = try await h.environment.database.read { db in
            try Int64.fetchOne(db, sql: """
                SELECT id FROM item WHERE verification = 'rejected'
                """)
        }
        let rejectedID = try #require(rejected)

        // `select` excludes rejected items, so a fresh session can never reach it.
        let planned = PlannedItem(conceptID: h.conceptID, band: .medium,
                                  targetRating: 1100, purpose: .practice)
        for _ in 0..<5 {
            let picked = try await h.environment.itemRepository.select(
                for: planned, skillID: h.skillID)
            #expect(picked?.id != rejectedID, "a rejected item was offered again")
        }
    }

    @Test("Answering the prompt removes it, so it cannot be voted on twice")
    func promptIsConsumed() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await answerOne(h)
        await h.environment.session.confirmItem(isSound: true)

        guard case .feedback(let feedback)? = h.environment.session.screen?.stage else {
            Issue.record("expected feedback"); return
        }
        #expect(feedback.verification == nil)
    }

    // MARK: - What it unlocks

    /// The whole point. `FR-ITM-05` gates mastery on verification, so before this path
    /// existed a local-only setup could study forever and never move θ.
    @Test("A confirmed item moves mastery on the next attempt; an unverified one does not")
    func confirmationUnlocksMastery() async throws {
        let h = try await harness(items: 8); defer { h.cleanUp() }

        // First session: everything unverified, so nothing may count.
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        for _ in 0..<4 {
            await answerOne(h)
            await h.environment.session.advance()
            h.clock.advance(by: 30)
        }
        await h.environment.session.exit()

        var masteryRows = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM concept_mastery") ?? 0
        }
        #expect(masteryRows == 0, "an unverified item moved mastery, against FR-ITM-05")

        // Confirm the pool, as the learner would item by item.
        try await h.environment.database.write { db in
            try db.execute(sql: "UPDATE item SET verification = 'user_confirmed'")
        }

        // Second session: the same studying now counts.
        h.clock.advance(by: 3 * 86_400)
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await answerOne(h)

        masteryRows = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM concept_mastery") ?? 0
        }
        #expect(masteryRows > 0,
                "a confirmed item still did not move mastery — θ would sit at 1200 forever")

        let theta = try await h.environment.database.read { db in
            try Double.fetchOne(db, sql: "SELECT theta FROM concept_mastery LIMIT 1")
        }
        #expect((theta ?? 1200) > 1200, "a correct answer did not raise θ")
    }
}
