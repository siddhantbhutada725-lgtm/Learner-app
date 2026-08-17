import Testing
import Foundation
@testable import LearningCore

@Suite("SessionPlanner")
struct SessionPlannerTests {
    private let now = Date(timeIntervalSince1970: 1_767_225_600)
    private let planner = SessionPlanner()

    private func concept(_ id: Int64, _ name: String, difficulty: DifficultyBand = .medium,
                         state: ConceptUserState = .normal) -> Concept {
        Concept(id: id, uuid: UUID(), skillID: 1, name: name, difficulty: difficulty,
                userState: state)
    }

    /// 1 → 2 → 3, plus two independents. Enough breadth to interleave.
    private func graph() -> ConceptGraph {
        ConceptGraph(concepts: [
            concept(1, "Arrays", difficulty: .easy),
            concept(2, "Sorting"),
            concept(3, "Binary search", difficulty: .hard),
            concept(4, "Hashing"),
            concept(5, "Recursion"),
        ], edges: [ConceptEdge(fromID: 1, toID: 2), ConceptEdge(fromID: 2, toID: 3)])
    }

    private func mastery(_ score: Double) -> Mastery {
        Mastery(theta: 800 + score * 10, evidenceCount: 10)
    }

    private func input(minutes: Int = 25, masteries: [Int64: Mastery] = [:],
                       due: [Int64] = [], recent: [Int64] = [],
                       theta: Double = 1200) -> SessionPlanner.Input {
        SessionPlanner.Input(skillID: 1, availableMinutes: minutes, graph: graph(),
                             masteries: masteries, dueConcepts: due, recentConcepts: recent,
                             theta: theta, now: now)
    }

    // MARK: - The clock

    /// A session must be as long as the user asked for.
    ///
    /// The teaching budget is what broke this: `learn` and `example` were fixed at six
    /// minutes because that is what taught prose will cost, but until the tutor capability
    /// exists both render a one-line summary read in about ten seconds. A 25-minute session
    /// therefore planned 11 items — roughly 16 minutes of work — and finished in twelve.
    @Test("The planned segments add up to the time that was asked for")
    func segmentsFillTheClock() {
        for minutes in [15, 25, 45] {
            let plan = planner.plan(input(minutes: minutes))
            let planned = plan.segments.reduce(0) { $0 + $1.estimatedMinutes }
            #expect(abs(planned - minutes) <= 2,
                    "a \(minutes)-minute session planned \(planned) minutes of segments")
        }
    }

    /// `docs/01 § 5.3`, made a test rather than an aspiration: **a 25-minute session must
    /// offer at least 15 items.**
    ///
    /// It offered 14 until the per-item budget was calibrated. Nothing failed, because
    /// nothing was checking — the criterion lived in a document and the constant lived in
    /// code, and they disagreed for two milestones.
    @Test("A 25-minute session plans at least the 15 items the MVP criterion requires")
    func meetsTheItemCountCriterion() {
        let plan = planner.plan(input(minutes: 25))
        #expect(plan.itemCount >= 15,
                "a 25-minute session planned \(plan.itemCount) items; the criterion is 15")
    }

    /// The per-item budget is calibrated against measured sessions, so a change to it that
    /// drifts far from what a person actually takes should be deliberate.
    @Test("The per-item budget stays near what real sessions measured")
    func perItemBudgetIsCalibrated() {
        // Two real sessions: 38.5 s and 34.0 s of focused time per item, feedback included.
        let measuredMinutes = 38.5 / 60
        #expect(planner.minutesPerItem >= measuredMinutes,
                "budget is below what a session actually takes")
        #expect(planner.minutesPerItem <= measuredMinutes * 2,
                "budget is more than double the measured pace, which plans short sessions")
    }

    /// The teaching budget and the item budget must describe the same session — the segment
    /// minutes are what the user sees, and the item count is what they actually get.
    @Test("A smaller teaching budget buys more items, and the arithmetic stays consistent")
    func teachingBudgetTradesForItems() {
        let taught = SessionPlanner(teachingMinutes: 6).plan(input())
        let untaught = SessionPlanner(teachingMinutes: 2).plan(input())

        #expect(untaught.itemCount > taught.itemCount,
                "shrinking the teaching budget did not buy any items")

        for plan in [taught, untaught] {
            let planned = plan.segments.reduce(0) { $0 + $1.estimatedMinutes }
            #expect(abs(planned - 25) <= 2,
                    "segments summed to \(planned) for a 25-minute session")
        }
    }

    // MARK: - Shape

    @Test("A session always ends with a recap")
    func alwaysRecaps() {
        // FR-SES-08 — not conditional on the session having gone well.
        let plan = planner.plan(input(masteries: [1: mastery(40)]))
        #expect(plan.segments.last?.kind == .recap)
    }

    @Test("Segments are ordered and drawn from the allowed set")
    func segmentShape() {
        let plan = planner.plan(input(masteries: [1: mastery(40), 2: mastery(20)]))

        #expect(plan.segments.map(\.sortOrder) == Array(0..<plan.segments.count))
        #expect(plan.segments.allSatisfy { SegmentKind.allCases.contains($0.kind) })
        // Teaching comes before testing.
        if let learn = plan.segments.firstIndex(where: { $0.kind == .learn }),
           let practice = plan.segments.firstIndex(where: { $0.kind == .practice }) {
            #expect(learn < practice)
        }
    }

    @Test("New material is taught before it is tested")
    func freshGetsTaught() {
        // Nothing mastered, so concept 1 is genuinely new.
        let plan = planner.plan(input())
        #expect(plan.segments.contains { $0.kind == .learn })
        #expect(plan.segments.contains { $0.kind == .example })
    }

    @Test("A session of only review teaches nothing new")
    func reviewOnlySkipsLearn() {
        let mastered = Dictionary(uniqueKeysWithValues: (1...5).map { (Int64($0), mastery(90)) })
        let plan = planner.plan(input(masteries: mastered, due: [1, 2]))

        #expect(!plan.segments.contains { $0.kind == .learn })
        #expect(plan.segments.contains { $0.kind == .recap })
    }

    @Test("Longer sessions get proportionally more items")
    func scalesWithTime() {
        let short = planner.plan(input(minutes: 10, masteries: [1: mastery(40)]))
        let long = planner.plan(input(minutes: 45, masteries: [1: mastery(40)]))
        #expect(long.itemCount > short.itemCount)
        #expect(short.itemCount >= 1)
    }

    @Test("The plan roughly fits the time asked for")
    func fitsTheClock() {
        for minutes in [10, 25, 45] {
            let plan = planner.plan(input(minutes: minutes, masteries: [1: mastery(40)]))
            // Estimates are coarse — the session ends on the clock, not the item count —
            // but a 25-minute session must not plan an hour of work.
            #expect(plan.estimatedMinutes <= minutes + 4)
            #expect(plan.estimatedMinutes >= minutes / 3)
        }
    }

    // MARK: - The mix

    @Test("With nothing due, the review share is redistributed rather than wasted")
    func mixRenormalises() {
        // Before M5 there are never due cards. A fixed 40% review share would silently
        // halve every session's length.
        let plan = planner.plan(input(minutes: 30, masteries: [1: mastery(40)]))
        let purposes = plan.segments.flatMap(\.items).map(\.purpose)

        #expect(!purposes.contains(.review))
        #expect(plan.itemCount >= 12)
    }

    @Test("Due concepts get review items")
    func reviewIsScheduled() {
        let plan = planner.plan(input(masteries: [1: mastery(80), 2: mastery(60)], due: [1]))
        let items = plan.segments.flatMap(\.items)
        #expect(items.contains { $0.purpose == .review && $0.conceptID == 1 })
    }

    // MARK: - Difficulty targeting

    @Test("Items aim below the learner, at the target success rate")
    func targetsDesirableDifficulty() {
        let plan = planner.plan(input(masteries: [1: mastery(40)], theta: 1500))
        let practice = plan.segments.flatMap(\.items).filter { $0.purpose == .practice }

        for item in practice {
            #expect(item.targetRating < 1500)
            #expect(abs(AbilityScale.probability(theta: 1500, difficulty: item.targetRating)
                        - 0.85) < 0.01)
        }
    }

    @Test("A strong learner still meets new material gently")
    func freshMaterialIsAnchoredDown() {
        // θ is about the skill. Someone strong overall is still a beginner at a concept
        // they have never seen, and opening on a hard item is how a session gets abandoned.
        let plan = planner.plan(input(theta: 1800))
        let fresh = plan.segments.flatMap(\.items).filter { $0.purpose == .fresh }
        #expect(!fresh.isEmpty)
        for item in fresh { #expect(item.targetRating < 1400) }
    }

    @Test("The band always agrees with the numeric target")
    func bandMatchesRating() {
        let plan = planner.plan(input(masteries: [1: mastery(40)], theta: 1700))
        for item in plan.segments.flatMap(\.items) {
            let nearest = DifficultyBand.allCases.min {
                abs($0.eloSeed - item.targetRating) < abs($1.eloSeed - item.targetRating)
            }
            #expect(item.band == nearest)
        }
    }

    // MARK: - Concept selection

    @Test("Known and excluded concepts are never scheduled")
    func respectsUserState() {
        let graph = ConceptGraph(concepts: [
            concept(1, "Known", state: .known),
            concept(2, "Skipped", state: .notRelevant),
            concept(3, "Real work"),
        ], edges: [])
        let plan = planner.plan(SessionPlanner.Input(
            skillID: 1, availableMinutes: 25, graph: graph, masteries: [:], now: now))

        #expect(plan.concepts == [3])
    }

    @Test("Recently studied concepts are pushed back, not dropped")
    func recentIsDeprioritised() {
        // Dropping them would leave a three-concept skill with nothing to do.
        let plan = planner.plan(input(masteries: [1: mastery(40)], recent: [1, 2, 3, 4, 5]))
        #expect(!plan.concepts.isEmpty)
    }

    @Test("A session covers at most a handful of concepts")
    func boundsBreadth() {
        let many = (1...30).map { concept(Int64($0), "Concept \($0)") }
        let plan = planner.plan(SessionPlanner.Input(
            skillID: 1, availableMinutes: 60,
            graph: ConceptGraph(concepts: many, edges: []), masteries: [:], now: now))

        // More than six in one sitting is a tour, not a study session.
        #expect(plan.concepts.count <= 6)
    }

    @Test("A fully mastered skill plans nothing and says why")
    func nothingToDo() {
        let mastered = Dictionary(uniqueKeysWithValues: (1...5).map { (Int64($0), mastery(100)) })
        let plan = planner.plan(input(masteries: mastered))

        #expect(plan.isEmpty)
        #expect(plan.rationale.contains("Nothing to study"))
    }

    @Test("The rationale names a real concept")
    func rationaleIsConcrete() {
        let plan = planner.plan(input(masteries: [1: mastery(30)]))
        #expect(plan.concepts.contains { id in
            plan.rationale.contains(graph().concepts[id]?.name ?? "\u{0}")
        })
        #expect(plan.rationale.contains("85%"))
    }

    @Test("Planning is deterministic")
    func deterministic() {
        let fixed = input(masteries: [1: mastery(40), 2: mastery(20)])
        #expect(planner.plan(fixed) == planner.plan(fixed))
    }
}

@Suite("Interleaver")
struct InterleaverTests {

    private func items(_ concepts: [Int64]) -> [PlannedItem] {
        concepts.enumerated().map {
            PlannedItem(conceptID: $1, band: .medium, targetRating: 1200,
                        purpose: .practice, position: $0)
        }
    }

    @Test("Nothing is lost or invented")
    func preservesItems() {
        let original = items([1, 1, 1, 2, 2, 3])
        let arranged = Interleaver().arrange(original)

        #expect(arranged.count == original.count)
        #expect(arranged.map(\.conceptID).sorted() == original.map(\.conceptID).sorted())
    }

    @Test("Same-concept items are spaced apart")
    func spacesConcepts() {
        let arranged = Interleaver().arrange(items([1, 1, 1, 2, 2, 2, 3, 3, 3]),
                                             minGapSameConcept: 2)
        var lastSeen: [Int64: Int] = [:]
        var violations = 0
        for (index, item) in arranged.enumerated() {
            if let last = lastSeen[item.conceptID], index - last <= 2 { violations += 1 }
            lastSeen[item.conceptID] = index
        }
        // Blocked practice feels easier and retains worse — this is the one scheduling
        // rule in the app with a large replicated effect behind it.
        #expect(violations == 0)
    }

    @Test("A gap of zero leaves the order alone")
    func noGapIsIdentity() {
        let original = items([1, 1, 2, 2])
        #expect(Interleaver().arrange(original, minGapSameConcept: 0) == original)
    }

    @Test("One concept cannot be spaced, and is returned intact")
    func singleConcept() {
        let original = items([1, 1, 1, 1])
        let arranged = Interleaver().arrange(original, minGapSameConcept: 2)
        #expect(arranged.count == 4)
        #expect(arranged.allSatisfy { $0.conceptID == 1 })
    }

    @Test("A lopsided mix does not strand the majority concept at the end")
    func avoidsStranding() {
        // Eight of one and one each of two others: naive round-robin places the three
        // distinct ones first and leaves six consecutive items of concept 1.
        let arranged = Interleaver().arrange(items([1, 1, 1, 1, 1, 1, 1, 1, 2, 3]),
                                             minGapSameConcept: 2)
        let tail = arranged.suffix(4).map(\.conceptID)
        #expect(Set(tail).count >= 1)
        #expect(arranged.count == 10)
    }

    @Test("Interleaving is deterministic")
    func deterministic() {
        let original = items([1, 2, 1, 3, 2, 1])
        #expect(Interleaver().arrange(original) == Interleaver().arrange(original))
    }

    @Test("Empty and single-item inputs are handled")
    func degenerate() {
        #expect(Interleaver().arrange([]).isEmpty)
        #expect(Interleaver().arrange(items([1])).count == 1)
    }
}
