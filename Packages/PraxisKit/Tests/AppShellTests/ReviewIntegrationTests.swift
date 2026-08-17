import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import FeatureToday
@testable import AppShell

/// `SessionPlanner.Input.dueConcepts` reaching the planner, and what it does to the session.
///
/// **This suite exists because of the M4 lesson, applied before the fact rather than after.**
/// `dueConcepts` has been a parameter since M4 and has been empty on every call — a computed
/// value nobody consumed is exactly the shape of the two bugs that shipped in M4 with green
/// unit tests behind them. So the assertions here are about what reached the *plan*, driven
/// through the real composition root, not about what `ReviewQueue` returns in isolation.
///
/// No model involved: cards are inserted directly and answers are multiple choice, so this
/// stays deterministic and inside preflight.
@Suite("Review integration", .serialized)
@MainActor
struct ReviewIntegrationTests {

    private struct Harness {
        let environment: AppEnvironment
        let clock: TestClock
        let skillID: Int64
        let conceptIDs: [Int64]
        @MainActor func cleanUp() {
            try? FileManager.default.removeItem(at: environment.paths.root)
        }
    }

    /// Four concepts and a pool of items, so the planner has room to choose review over
    /// everything else rather than being forced into it.
    private func harness() async throws -> Harness {
        let environment = try AppEnvironment.temporary()
        let clock = environment.clock as! TestClock

        let domains = try await environment.repository.domains()
        let skillID = try await environment.repository.createSkill(domainID: domains[0].id,
                                                                   name: "DSA")
        var conceptIDs: [Int64] = []
        for name in ["Arrays", "Sorting", "Hashing", "Graphs"] {
            conceptIDs.append(try await environment.repository.createConcept(
                skillID: skillID, name: name, summary: "about \(name)"))
        }

        var drafts: [ItemRepository.Draft] = []
        for conceptID in conceptIDs {
            for index in 0..<8 {
                drafts.append(ItemRepository.Draft(
                    item: Item(id: 0, uuid: UUID(), skillID: skillID, kind: .mcq,
                               difficulty: .medium, eloRating: 1000 + Double(index) * 40,
                               prompt: "Q \(conceptID)-\(index)",
                               verification: .crossModel),
                    options: [ItemOption(sortOrder: 0, body: "right", isCorrect: true),
                              ItemOption(sortOrder: 1, body: "wrong")],
                    conceptIDs: [conceptID]))
            }
        }
        try await environment.itemRepository.insert(drafts)

        return Harness(environment: environment, clock: clock, skillID: skillID,
                       conceptIDs: conceptIDs)
    }

    /// Adds a card for a concept and lets it into the schedule, due now.
    private func dueCard(_ h: Harness, conceptID: Int64, front: String) async throws {
        let ids = try await h.environment.cardRepository.insert(
            [.init(conceptID: conceptID, front: front, back: "back")])
        try await h.environment.cardRepository.approve(cardIDs: ids)
    }

    // MARK: - The wiring

    @Test("With nothing due, the plan has no review items — as it always has")
    func noReviewWhenNothingIsDue() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")

        let plan = try #require(h.environment.session.screen)
        #expect(plan.progress.itemsTotal > 0)

        let purposes = try plannedPurposes(h)
        #expect(!purposes.contains(.review))
    }

    /// The assertion the whole milestone turns on.
    @Test("A due card puts its concept in the plan as review")
    func dueCardReachesThePlan() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        // Graphs is the deepest concept and would not otherwise be chosen — so if it turns
        // up, it is because review selection put it there and nothing else could have.
        try await dueCard(h, conceptID: h.conceptIDs[3], front: "what is a DAG?")

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let items = try plannedItems(h)

        #expect(items.contains { $0.conceptID == h.conceptIDs[3] && $0.purpose == .review },
                "the due concept never reached the plan as review — dueConcepts is not wired")
    }

    @Test("An unapproved card is not due, and does not reach the plan")
    func unapprovedCardIsNotDue() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        _ = try await h.environment.cardRepository.insert(
            [.init(conceptID: h.conceptIDs[3], front: "unapproved", back: "b")])

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let purposes = try plannedPurposes(h)
        #expect(!purposes.contains(.review))
    }

    /// `FR-SRS-05`. A leech is re-taught, not drilled — so it must not appear as review.
    @Test("A leeched card does not put its concept into the review slot")
    func leechIsNotReview() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        let ids = try await h.environment.cardRepository.insert(
            [.init(conceptID: h.conceptIDs[3], front: "a leech", back: "b")])
        try await h.environment.cardRepository.approve(cardIDs: ids)
        try await h.environment.cardRepository.markLeech(cardID: ids[0])

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let items = try plannedItems(h)
        #expect(!items.contains { $0.conceptID == h.conceptIDs[3] && $0.purpose == .review })
    }

    @Test("Today's offer reflects what is due, not just what is next")
    func todayReflectsReview() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        try await dueCard(h, conceptID: h.conceptIDs[3], front: "due on Today")

        await h.environment.knowledge.loadAll()
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)

        let primary = try #require(h.environment.session.today?.primary)
        #expect(primary.why.localizedCaseInsensitiveContains("review"),
                "Today does not mention review with a card due: “\(primary.why)”")
    }

    @Test("Today shows a review card only when something is actually due")
    func todayReviewCard() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        await h.environment.knowledge.loadAll()
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)
        #expect(h.environment.session.today?.suggestions.isEmpty == true,
                "Today advertised review with nothing due")

        try await dueCard(h, conceptID: h.conceptIDs[0], front: "a due card")
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)

        let suggestion = try #require(
            h.environment.session.today?.suggestions.first { $0.kind == .review })
        #expect(suggestion.detail.contains("1 card"))
    }

    /// The backlog wording has to be the same promise Today makes and S07 keeps.
    @Test("A capped day is described as spread forward, not as a debt")
    func todayStatesTheBacklog() {
        let suggestions = SessionStore.reviewSuggestions(
            (concepts: [], due: 40, deferred: 100), secondsPerCard: nil)
        let detail = try? #require(suggestions.first?.detail)
        #expect(detail?.contains("140 due") == true)
        #expect(detail?.contains("40 today") == true)
        #expect(detail?.contains("Nothing is lost") == true)
    }

    /// The estimate comes from the learner's own median, and is omitted when there is no
    /// history — a made-up constant is the sort of number that trains people to ignore every
    /// other number on the screen.
    @Test("The review estimate uses real timings, or says nothing")
    func reviewDurationEstimate() {
        let none = SessionStore.reviewSuggestions((concepts: [], due: 30, deferred: 0),
                                                  secondsPerCard: nil)
        #expect(none.first?.detail.contains("min") == false)

        let timed = SessionStore.reviewSuggestions((concepts: [], due: 30, deferred: 0),
                                                   secondsPerCard: 24)
        #expect(timed.first?.detail.contains("~12 min") == true,
                "got “\(timed.first?.detail ?? "")”")

        // A handful of quick cards should not read as "~0 min".
        let tiny = SessionStore.reviewSuggestions((concepts: [], due: 2, deferred: 0),
                                                  secondsPerCard: 8)
        #expect(tiny.first?.detail.contains("under a minute") == true)
    }

    // MARK: - Tomorrow

    /// `docs/01 § 5.5`: tomorrow's Today shows reviews scheduled by FSRS, and the counts are
    /// sane. Built during M5 and never exercised — no card had ever been approved, so the
    /// whole path from "answered a card today" to "it comes back on the right day" had
    /// never run end to end.
    @Test("Reviewing today puts the right cards back on tomorrow's Today")
    func tomorrowShowsWhatFSRSScheduled() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        await h.environment.knowledge.loadAll()

        // Five approved cards, all due now.
        for (index, conceptID) in h.conceptIDs.enumerated() {
            try await dueCard(h, conceptID: conceptID, front: "card \(index)")
        }
        try await dueCard(h, conceptID: h.conceptIDs[0], front: "card 4")

        await h.environment.review.refreshCounts()
        #expect(h.environment.review.dueCount == 5)

        // Three remembered comfortably, two failed.
        //
        // `easy`, not `good`: a single `good` on a *new* card does not graduate it, it moves
        // to the second learning step and is due ten minutes later — so a first draft of this
        // test expected 2 cards tomorrow and correctly got 5. The learning ladder is
        // 1 min → 10 min → graduate, and `easy` skips it.
        await h.environment.review.start()
        var rated = 0
        for _ in 0..<20 {
            guard case .asking? = h.environment.review.screen?.stage else { break }
            h.environment.review.reveal()
            await h.environment.review.rate(rated < 3 ? .easy : .again)
            rated += 1
            h.clock.advance(by: 20)
        }
        #expect(rated == 5)

        // Tomorrow.
        h.clock.advance(by: 86_400)
        await h.environment.review.refreshCounts()
        await h.environment.session.loadToday(skills: h.environment.knowledge.skills)

        // The two failures are back; the three graduated ones are not — `easy` schedules them
        // days out, `again` keeps a card in the learning steps and it returns almost at once.
        #expect(h.environment.review.dueCount == 2,
                "tomorrow offered \(h.environment.review.dueCount) cards, expected the 2 failed")

        let suggestion = try #require(
            h.environment.session.today?.suggestions.first { $0.kind == .review },
            "Today did not offer review with cards due tomorrow")
        #expect(suggestion.detail.contains("2 cards"))

        // Sane means bounded: never more than exist, never negative.
        let forecast = await h.environment.review.forecast(days: 14)
        #expect(forecast.allSatisfy { $0 >= 0 && $0 <= 5 },
                "forecast contained an impossible count: \(forecast)")
        #expect(forecast.reduce(0, +) <= 5,
                "the fortnight forecast promised more reviews than there are cards")
    }

    // MARK: - The mix

    /// The question worth asking before FSRS lands rather than after: `SessionPlanner.Mix`
    /// re-normalises over non-empty buckets, so the moment review stops being empty the split
    /// changes. A 25-minute session must still be a 25-minute session.
    @Test("A 25-minute session stays the same length once review is no longer empty")
    func sessionLengthSurvivesReview() async throws {
        let h = try await harness(); defer { h.cleanUp() }

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let before = try #require(h.environment.session.screen).progress.itemsTotal
        await h.environment.session.exit()

        for (index, conceptID) in h.conceptIDs.prefix(2).enumerated() {
            try await dueCard(h, conceptID: conceptID, front: "due \(index)")
        }
        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let after = try #require(h.environment.session.screen).progress.itemsTotal

        #expect(after > 0)
        // The budget is computed from the clock before the mix splits it, so the split can
        // move work between buckets but must not change how much there is. One item of slack
        // for the rounding that hands the remainder to practice.
        #expect(abs(after - before) <= 1,
                "session length moved from \(before) to \(after) items when review filled")
    }

    /// With enough due, review takes the session over — and the plan drops the teaching
    /// segments, which is what frees the six minutes they were budgeted.
    @Test("Enough due work turns the session into a review session")
    func reviewCanDominate() async throws {
        let h = try await harness(); defer { h.cleanUp() }
        for (index, conceptID) in h.conceptIDs.enumerated() {
            try await dueCard(h, conceptID: conceptID, front: "due \(index)")
        }

        await h.environment.session.start(skillID: h.skillID, minutes: 25, skillName: "DSA")
        let items = try plannedItems(h)
        let review = items.filter { $0.purpose == .review }.count

        #expect(review > items.count / 2,
                "review was \(review) of \(items.count) with every concept due")
        #expect(h.environment.session.screen != nil)
    }

    // MARK: - Reading the plan back

    /// **The plan the store actually built**, never one the test recomputed.
    ///
    /// The first version of this helper rebuilt the plan from the repositories, and every
    /// assertion below passed with `dueConcepts` unwired from `SessionStore` — it was
    /// checking that `SessionPlanner` and `ReviewQueue` agree with each other, which was
    /// never in doubt. Mutation-testing the suite is what caught it: unwiring the call site
    /// failed one test out of seven. Reading `lastPlan` fails six.
    private func plannedItems(_ h: Harness) throws -> [PlannedItem] {
        let plan = try #require(h.environment.session.lastPlan,
                                "the store built no plan")
        return plan.segments.flatMap(\.items)
    }

    private func plannedPurposes(_ h: Harness) throws -> Set<PlannedItem.Purpose> {
        Set(try plannedItems(h).map(\.purpose))
    }
}
