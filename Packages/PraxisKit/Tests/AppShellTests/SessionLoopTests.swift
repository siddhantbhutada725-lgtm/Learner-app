import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import FeatureSession
import FeatureToday
@testable import AppShell

/// The core loop, end to end, through the real composition root.
///
/// Every part of this loop is unit-tested somewhere else. **The wiring is not**, and the two
/// worst bugs in M4 so far were both wiring: a difficulty band computed and then never used,
/// and a verifier built and called from nowhere. Both had passing unit tests. This suite
/// drives `SessionStore` exactly as the UI does — start, answer, advance, recap — and asserts
/// what actually landed in the database afterwards.
///
/// No model is involved: items are seeded and the answers are multiple choice, which grades
/// locally. That keeps it deterministic and inside preflight rather than at the mercy of
/// whatever Ollama says today.
@Suite("Session loop (integration)", .serialized)
@MainActor
struct SessionLoopTests {

    private struct Harness {
        let environment: AppEnvironment
        let clock: TestClock
        let skillID: Int64
        let conceptIDs: [Int64]
        @MainActor func cleanUp() {
            try? FileManager.default.removeItem(at: environment.paths.root)
        }
    }

    /// A skill with three concepts and a pool of easy multiple-choice items, all verified so
    /// they are allowed to move mastery.
    private func harness(itemsPerConcept: Int = 6,
                         verification: VerificationStatus = .crossModel) async throws -> Harness {
        let environment = try AppEnvironment.temporary()
        let clock = environment.clock as! TestClock

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                   name: "DSA")
        var conceptIDs: [Int64] = []
        for name in ["Arrays", "Sorting", "Hashing"] {
            conceptIDs.append(try await environment.repository.createConcept(
                skillID: skillID, name: name, summary: "about \(name)"))
        }
        try? await environment.repository.addEdge(from: conceptIDs[0], to: conceptIDs[1],
                                                  skillID: skillID)

        var drafts: [ItemRepository.Draft] = []
        for conceptID in conceptIDs {
            for index in 0..<itemsPerConcept {
                drafts.append(ItemRepository.Draft(
                    item: Item(id: 0, uuid: UUID(), skillID: skillID, kind: .mcq,
                               difficulty: .medium, eloRating: 1000 + Double(index) * 60,
                               prompt: "Question \(conceptID)-\(index)",
                               explanation: "because", verification: verification),
                    options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                              ItemOption(sortOrder: 1, body: "wrong",
                                         rationale: "a tempting mistake")],
                    conceptIDs: [conceptID]))
            }
        }
        try await environment.itemRepository.insert(drafts)

        return Harness(environment: environment, clock: clock, skillID: skillID,
                       conceptIDs: conceptIDs)
    }

    /// Answers the current question, always correctly unless told otherwise.
    private func answer(_ h: Harness, correct: Bool = true) async {
        guard case .question(let question)? = h.environment.session.screen?.stage else { return }
        let option = question.options.first { correct ? $0.body == "right" : $0.body == "wrong" }
        await h.environment.session.answer(option: option?.id, text: nil)
    }

    /// Drives the loop to completion, answering as instructed.
    @discardableResult
    private func play(_ h: Harness, correct: Bool = true, limit: Int = 60) async -> Int {
        var answered = 0
        for _ in 0..<limit {
            switch h.environment.session.screen?.stage {
            case .question:
                await answer(h, correct: correct)
                answered += 1
            case .learn, .feedback:
                await h.environment.session.advance()
            case .recap, .unavailable, .none:
                return answered
            case .preparing, .code:
                await h.environment.session.advance()
            }
            h.clock.advance(by: 20)
        }
        return answered
    }

    // MARK: - The loop

    @Test("A session runs from Start to recap and records what happened")
    func fullLoop() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let answered = await play(h)

        #expect(answered > 0)
        guard case .recap(let recap)? = h.environment.session.screen?.stage else {
            Issue.record("expected a recap, got \(String(describing: h.environment.session.screen?.stage))")
            return
        }
        #expect(recap.itemsAttempted == answered)
        #expect(recap.itemsCorrect == answered)

        // FR-SES-08: the recap is not decoration — it reports what is in the database.
        let stored = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attempt") ?? 0
        }
        #expect(stored == answered)
    }

    /// `FR-SES-05`. Focus is time the learner was actually there.
    ///
    /// This was wall-clock until today — `checkpoint()` wrote `now - startedAt`, and
    /// `SessionPolicy.attention` had no callers at all — so a session left open while
    /// someone made coffee recorded the coffee as study. The fix went in this morning with
    /// no test behind it, which is the same omission this codebase has been finding all day.
    @Test("Time spent away is not counted as focus")
    func focusExcludesIdleTime() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")

        // Two answers, thirty seconds apart: present throughout.
        await answer(h)
        h.clock.advance(by: 30)
        await h.environment.session.advance()
        await answer(h)
        h.clock.advance(by: 30)
        await h.environment.session.advance()

        let working = try await focusSeconds(h)
        #expect(working > 0, "no focus was credited for a session being worked")

        // Now walk away for an hour, well past the idle threshold, and come back.
        h.clock.advance(by: 3_600)
        await answer(h)
        await h.environment.session.advance()

        let afterBreak = try await focusSeconds(h)
        #expect(afterBreak < working + 600,
                """
                the hour away was counted as focus: \(working)s before, \(afterBreak)s after
                """)
        // And elapsed *does* include it — the two numbers mean different things.
        let elapsed = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT elapsed_seconds FROM session LIMIT 1") ?? 0
        }
        #expect(elapsed > 3_600, "elapsed should be wall-clock, and was \(elapsed)s")
    }

    private func focusSeconds(_ h: Harness) async throws -> Int {
        try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT focus_seconds FROM session LIMIT 1") ?? 0
        }
    }

    /// The recap reports concepts the session actually reached, not the ones it intended to.
    ///
    /// A thin pool routinely means planned concepts get skipped — `select` returns nothing
    /// and the slot is passed over — so the plan is an intention, not a record. The guard
    /// keyed off `itemsDone > 0`, which meant answering a single item listed *every* planned
    /// concept as having moved, including ones the learner never saw. A recap that credits
    /// work you did not do is worse than one that credits nothing.
    @Test("The recap does not claim concepts the session never reached")
    func recapOnlyReportsReachedConcepts() async throws {
        // Items for one concept only, so the plan wants three and can serve one.
        let environment = try AppEnvironment.temporary()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }
        let clock = environment.clock as! TestClock

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                    name: "DSA")
        var conceptIDs: [Int64] = []
        for name in ["Arrays", "Sorting", "Hashing"] {
            conceptIDs.append(try await environment.repository.createConcept(
                skillID: skillID, name: name, summary: "about \(name)"))
        }
        try await environment.itemRepository.insert((0..<6).map { index in
            ItemRepository.Draft(
                item: Item(id: 0, uuid: UUID(), skillID: skillID, kind: .mcq,
                           difficulty: .medium, eloRating: 1100,
                           prompt: "Q\(index)", verification: .crossModel),
                options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                          ItemOption(sortOrder: 1, body: "wrong")],
                conceptIDs: [conceptIDs[0]])
        })

        await environment.session.start(skillID: skillID, minutes: 25, skillName: "DSA")
        for _ in 0..<40 {
            guard let stage = environment.session.screen?.stage else { break }
            if case .recap = stage { break }
            if case .unavailable = stage { break }
            if case .question(let question) = stage {
                await environment.session.answer(
                    option: question.options.first { $0.body == "right" }?.id, text: nil)
            } else {
                await environment.session.advance()
            }
            clock.advance(by: 20)
        }

        guard case .recap(let recap)? = environment.session.screen?.stage else {
            Issue.record("session did not reach a recap"); return
        }
        let plan = try #require(environment.session.lastPlan)
        try #require(plan.concepts.count > 1, "the plan must want more than one concept")
        #expect(recap.itemsAttempted > 0, "nothing was answered, so this proves nothing")

        // Only the concept that had items can have been reached.
        let claimed = Set(recap.moved.map(\.conceptID))
        #expect(claimed.isSubset(of: [conceptIDs[0]]),
                "the recap claimed concepts with no items in the pool: \(recap.moved.map(\.name))")
    }

    @Test("Answers are durable before the UI advances")
    func attemptsAreDurable() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        // A session on new material opens by teaching it, so step to the first question.
        while case .learn? = h.environment.session.screen?.stage {
            await h.environment.session.advance()
        }
        await answer(h)

        // The row must exist the moment feedback is on screen — not after advancing.
        guard case .feedback? = h.environment.session.screen?.stage else {
            Issue.record("expected feedback"); return
        }
        let count = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attempt WHERE score IS NOT NULL") ?? 0
        }
        #expect(count == 1)
    }

    /// The distractor rationale is generated, stored, loaded, and has a view that renders
    /// it — and `SessionStore` passed `chosenRationale: nil`, so it was never once shown.
    ///
    /// Found by rendering S02 and looking at it. The prompt calls this line the place
    /// "where most of the teaching in a practice question actually happens", the schema has
    /// carried it since `v005`, and nothing asserted it reached the screen. The M4 lesson a
    /// fourth time: computed, persisted, never consumed.
    @Test("A wrong answer is told why the option it picked was tempting")
    func wrongAnswerShowsTheDistractorRationale() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        while case .learn? = h.environment.session.screen?.stage {
            await h.environment.session.advance()
        }
        await answer(h, correct: false)

        guard case .feedback(let feedback)? = h.environment.session.screen?.stage else {
            Issue.record("expected feedback"); return
        }
        #expect(feedback.chosenRationale == "a tempting mistake")
    }

    @Test("A correct answer is not handed a distractor's rationale")
    func correctAnswerHasNoDistractorRationale() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        while case .learn? = h.environment.session.screen?.stage {
            await h.environment.session.advance()
        }
        await answer(h, correct: true)

        guard case .feedback(let feedback)? = h.environment.session.screen?.stage else {
            Issue.record("expected feedback"); return
        }
        // The line reads "why someone picks this". After a right answer it is a
        // non-sequitur, and S02 styles it as the trap you fell into.
        #expect(feedback.chosenRationale == nil)
    }

    @Test("Correct answers raise θ and move the concept's mastery")
    func masteryMoves() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await play(h, correct: true)

        let masteries = try await h.environment.repository.masteries(forSkill: h.skillID)
        #expect(!masteries.isEmpty)
        for (_, mastery) in masteries {
            #expect(mastery.evidenceCount > 0)
            // A measured attempt replaces an inferred estimate.
            #expect(!mastery.isPropagated)
            #expect(mastery.theta > 1200)
        }
    }

    @Test("An unverified item is practised but never moves mastery")
    func unverifiedDoesNotCount() async throws {
        // FR-ITM-05. The session should feel identical; only the estimate differs.
        let h = try await harness(verification: .unverified); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let answered = await play(h)

        #expect(answered > 0)
        let attempts = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attempt") ?? 0
        }
        #expect(attempts == answered)

        let masteries = try await h.environment.repository.masteries(forSkill: h.skillID)
        #expect(masteries.values.allSatisfy { $0.evidenceCount == 0 })
    }

    @Test("Item ratings move as they are answered")
    func itemRatingsUpdate() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await play(h)

        let moved = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM item WHERE elo_n > 0") ?? 0
        }
        #expect(moved > 0)
    }

    // MARK: - FR-SES-04

    @Test("A session interrupted mid-way resumes where it left off")
    func resumesAfterInterruption() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")

        // Answer a couple, then walk away exactly as ⌘W does.
        await answer(h); await h.environment.session.advance()
        await answer(h); await h.environment.session.advance()
        let before = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attempt") ?? 0
        }
        await h.environment.session.exit()
        #expect(h.environment.session.screen == nil)

        // Relaunch: Today offers the session back.
        await h.environment.knowledge.loadAll()
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)
        let resume = try #require(h.environment.session.today?.resume)

        await h.environment.session.resume(sessionID: resume.sessionID, skillName: "DSA")
        #expect(h.environment.session.screen != nil)
        // Nothing already answered was lost, and nothing was double-counted.
        let after = try await h.environment.database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attempt") ?? 0
        }
        #expect(after == before)
    }

    @Test("A resumed session never re-asks an item already answered")
    func resumeDoesNotRepeatItems() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")

        var seen: Set<Int64> = []
        for _ in 0..<3 {
            if case .question(let q)? = h.environment.session.screen?.stage { seen.insert(q.itemID) }
            await answer(h)
            await h.environment.session.advance()
        }
        await h.environment.session.exit()
        await h.environment.knowledge.loadAll()
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)
        let resume = try #require(h.environment.session.today?.resume)
        await h.environment.session.resume(sessionID: resume.sessionID, skillName: "DSA")

        // FR-ITM-09 within a session: seeing the same question twice is what makes practice
        // feel like padding.
        if case .question(let q)? = h.environment.session.screen?.stage {
            #expect(!seen.contains(q.itemID))
        }
    }

    @Test("A session left past its window expires rather than being offered")
    func expiredSessionIsNotOffered() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        await answer(h)
        await h.environment.session.exit()

        h.clock.advance(by: 25 * 3600)
        await h.environment.knowledge.loadAll()
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)

        // FR-SES-09: closed with partial credit, and Today offers a fresh session instead.
        #expect(h.environment.session.today?.resume == nil)
        let state = try await h.environment.database.read { db in
            try String.fetchOne(db, sql: "SELECT state FROM session LIMIT 1")
        }
        #expect(state == "expired")
    }

    // MARK: - FR-SES-06

    @Test("Getting everything right pushes the difficulty up")
    func difficultyRisesOnAStreak() async throws {
        let h = try await harness(itemsPerConcept: 10); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 40, skillName: "DSA")
        await play(h, correct: true)

        // The adaptation has to reach the pool, not just the streak counter — this is the
        // bug that shipped once already.
        //
        // Measured from the item's *seeded* difficulty, encoded in its prompt, rather than
        // from `elo_rating`: answering an item lowers its rating, so reading the column back
        // afterwards measures how much each item was beaten by, not how hard it was.
        let prompts = try await h.environment.database.read { db in
            try String.fetchAll(db, sql: """
                SELECT i.prompt_md FROM attempt a JOIN item i ON i.id = a.item_id
                 ORDER BY a.submitted_at, a.id
                """)
        }
        let difficulties = prompts.compactMap { Int($0.split(separator: "-").last ?? "") }
        try #require(difficulties.count >= 6)

        // Measured as a climb from the start, not first-half against last-half. A finite
        // pool empties: once the hard items are used up, selection legitimately falls back
        // to the easy ones it skipped, so the sequence rises and then descends. Averaging
        // the halves reads that descent as a failure to adapt when it is the opposite —
        // the descent only happens *because* the run climbed to the top of the pool.
        let start = difficulties.prefix(3).max() ?? 0
        let peak = difficulties.max() ?? 0
        #expect(peak > start + 3,
                "difficulty never climbed on an all-correct run: \(difficulties)")
        #expect(difficulties.firstIndex(of: peak) ?? 0 > 2,
                "the hardest item came too early to be a response to the streak")
    }

    // MARK: - Today

    @Test("Today offers a session when there is work, and says why")
    func todayOffersWork() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.knowledge.loadAll()
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)

        let primary = try #require(h.environment.session.today?.primary)
        #expect(primary.skillID == h.skillID)
        #expect(primary.itemCount > 0)
        #expect(!primary.why.isEmpty)
    }

    @Test("With no skills at all, Today is the first-run state")
    func todayFirstRun() async throws {
        let environment = try AppEnvironment.temporary()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        await environment.session.loadToday(skills: [])
        guard case .firstRun? = environment.session.today?.state else {
            Issue.record("expected firstRun"); return
        }
    }

    @Test("An empty item pool ends the session honestly rather than hanging")
    func emptyPool() async throws {
        // Nothing seeded: the planner has concepts but the pool has nothing to show.
        let environment = try AppEnvironment.temporary()
        defer { try? FileManager.default.removeItem(at: environment.paths.root) }

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                   name: "Empty")
        _ = try await environment.repository.createConcept(skillID: skillID, name: "Nothing")

        await environment.session.start(skillID: skillID, minutes: 25, skillName: "Empty")
        // A thin pool is a real, common state — it must land on the recap, not spin.
        var stage = environment.session.screen?.stage
        for _ in 0..<20 where stage != nil {
            if case .recap = stage { break }
            if case .unavailable = stage { break }
            await environment.session.advance()
            stage = environment.session.screen?.stage
        }
        switch stage {
        case .recap, .unavailable: break
        default: Issue.record("session did not terminate: \(String(describing: stage))")
        }
    }
}
