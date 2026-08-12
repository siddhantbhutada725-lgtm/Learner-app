import Testing
import Foundation
@testable import LearningCore

@Suite("RoadmapBuilder")
struct RoadmapBuilderTests {
    private let start = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01, UTC
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private func concept(_ id: Int64, _ name: String, difficulty: DifficultyBand = .medium,
                         minutes: Int = 30, state: ConceptUserState = .normal) -> Concept {
        Concept(id: id, uuid: UUID(), skillID: 1, name: name, difficulty: difficulty,
                estimatedMinutes: minutes, userState: state)
    }

    /// A chain 1→2→3 with two independent extras.
    private func chainGraph() -> ConceptGraph {
        ConceptGraph(concepts: [
            concept(1, "Arrays", difficulty: .easy),
            concept(2, "Sorting"),
            concept(3, "Binary search", difficulty: .hard),
            concept(4, "Bit tricks"),
            concept(5, "Hashing"),
        ], edges: [
            ConceptEdge(fromID: 1, toID: 2),
            ConceptEdge(fromID: 2, toID: 3),
        ])
    }

    private func mastery(_ score: Double) -> Mastery {
        // Ability-only, which is what a fresh diagnostic produces.
        Mastery(theta: 800 + score * 10, evidenceCount: 10)
    }

    // MARK: - Ordering

    @Test("Nothing is scheduled before its prerequisites")
    func respectsPrerequisites() {
        let graph = chainGraph()
        let order = RoadmapBuilder().order(graph: graph, masteries: [:])
        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })

        for edge in graph.edges where edge.kind.constrainsOrder {
            #expect(position[edge.fromID]! < position[edge.toID]!)
        }
        #expect(order.count == 5)
    }

    @Test("The same graph always produces the same order")
    func deterministic() {
        let builder = RoadmapBuilder()
        let graph = chainGraph()
        #expect(builder.order(graph: graph, masteries: [:])
                == builder.order(graph: graph, masteries: [:]))
    }

    @Test("Mastered, known, and excluded concepts are not scheduled")
    func skipsWhatIsDone() {
        let graph = ConceptGraph(concepts: [
            concept(1, "Mastered"),
            concept(2, "Known", state: .known),
            concept(3, "Not relevant", state: .notRelevant),
            concept(4, "Actual work"),
        ], edges: [])

        let order = RoadmapBuilder().order(graph: graph, masteries: [1: mastery(95)])
        #expect(order == [4])
    }

    @Test("A concept marked known does not block what depends on it")
    func knownPrerequisiteUnblocks() {
        let graph = ConceptGraph(concepts: [
            concept(1, "Arrays", state: .known),
            concept(2, "Sorting"),
        ], edges: [ConceptEdge(fromID: 1, toID: 2)])

        // Without treating out-of-scope concepts as satisfied, 2 is unreachable forever.
        #expect(RoadmapBuilder().order(graph: graph, masteries: [:]) == [2])
    }

    @Test("Among equally available concepts, the easier one comes first")
    func difficultyRamp() {
        let graph = ConceptGraph(concepts: [
            concept(1, "Hard thing", difficulty: .expert),
            concept(2, "Easy thing", difficulty: .easy),
        ], edges: [])

        #expect(RoadmapBuilder().order(graph: graph, masteries: [:]) == [2, 1])
    }

    @Test("A concept that unlocks more comes first, difficulty being equal")
    func unlockValueLeads() {
        let graph = ConceptGraph(concepts: [
            concept(1, "Isolated"),
            concept(2, "Hub"),
            concept(3, "Downstream A"),
            concept(4, "Downstream B"),
        ], edges: [
            ConceptEdge(fromID: 2, toID: 3),
            ConceptEdge(fromID: 2, toID: 4),
        ])

        #expect(RoadmapBuilder().order(graph: graph, masteries: [:]).first == 2)
    }

    @Test("A focus concept is pulled forward")
    func focusWins() {
        let graph = ConceptGraph(concepts: [
            concept(1, "Easy default", difficulty: .easy),
            concept(2, "Hard but pinned", difficulty: .expert, state: .focus),
        ], edges: [])

        #expect(RoadmapBuilder().order(graph: graph, masteries: [:]).first == 2)
    }

    @Test("A surviving cycle still produces a complete order")
    func cycleDoesNotTruncate() {
        // Cycle repair happens before persistence, but a plan built over a graph that
        // slipped through must still schedule everything rather than returning half of it.
        let graph = ConceptGraph(concepts: [
            concept(1, "A"), concept(2, "B"), concept(3, "C"),
        ], edges: [
            ConceptEdge(fromID: 1, toID: 2),
            ConceptEdge(fromID: 2, toID: 3),
            ConceptEdge(fromID: 3, toID: 1),
        ])

        let order = RoadmapBuilder().order(graph: graph, masteries: [:])
        #expect(order.count == 3)
        #expect(Set(order) == [1, 2, 3])
    }

    // MARK: - Nodes

    @Test("Every concept gets learning and practice, with periodic checkpoints")
    func nodeShape() {
        let blueprint = RoadmapBuilder(configuration: .init(assessmentEvery: 2))
            .build(graph: chainGraph(), masteries: [:], startingAt: start, calendar: calendar)

        #expect(blueprint.nodes.filter { $0.kind == .learn }.count == 5)
        #expect(blueprint.nodes.filter { $0.kind == .practice }.count == 5)
        // Five concepts, a checkpoint every two, plus a trailing one for the odd concept.
        #expect(blueprint.nodes.filter { $0.kind == .assessment }.count == 3)
        #expect(blueprint.nodes.filter(\.isMilestone).allSatisfy { $0.kind == .assessment })
        #expect(blueprint.nodes.map(\.sortOrder) == Array(0..<blueprint.nodes.count))
    }

    @Test("Partial mastery earns a shorter budget, but never a zero one")
    func partialMasteryShortensWork() {
        let graph = ConceptGraph(concepts: [concept(1, "Half known", minutes: 60)], edges: [])
        let builder = RoadmapBuilder()

        let fresh = builder.build(graph: graph, masteries: [:], startingAt: start,
                                  calendar: calendar)
        let partial = builder.build(graph: graph, masteries: [1: mastery(60)],
                                    startingAt: start, calendar: calendar)
        let nearlyThere = builder.build(graph: graph, masteries: [1: mastery(84)],
                                        startingAt: start, calendar: calendar)

        let learnMinutes = { (b: RoadmapBuilder.Blueprint) in
            b.nodes.first { $0.kind == .learn }!.estimatedMinutes
        }
        #expect(learnMinutes(partial) < learnMinutes(fresh))
        #expect(learnMinutes(nearlyThere) > 0)
        // Floored at 35% — partial knowledge still needs contact time.
        #expect(learnMinutes(nearlyThere) >= 21)
    }

    // MARK: - Scheduling

    @Test("No day is scheduled beyond its budget")
    func respectsDailyBudget() {
        let builder = RoadmapBuilder(configuration: .init(horizonDays: 30, weeklyMinutes: 210))
        let blueprint = builder.build(graph: chainGraph(), masteries: [:],
                                      startingAt: start, calendar: calendar)
        let budget = builder.dailyBudget(weekday: 2)   // 210/7 = 30

        for day in blueprint.days where !day.isRest {
            // One oversized item alone on a day is the documented exception.
            if day.items.count > 1 { #expect(day.plannedMinutes <= budget) }
        }
    }

    @Test("An item longer than a whole day still gets scheduled")
    func oversizedItemStillPlaced() {
        let graph = ConceptGraph(concepts: [concept(1, "Marathon", minutes: 300)], edges: [])
        let blueprint = RoadmapBuilder(configuration: .init(weeklyMinutes: 70))
            .build(graph: graph, masteries: [:], startingAt: start, calendar: calendar)

        // Otherwise the queue stalls on item one and the plan is silently empty.
        #expect(blueprint.unscheduled.isEmpty)
        #expect(blueprint.days.first(where: { !$0.items.isEmpty })?.items.first?
            .estimatedMinutes == 300)
    }

    @Test("Rest days get nothing and are marked as rest")
    func restDays() {
        // Weekends off: Calendar's 1 = Sunday, 7 = Saturday.
        let builder = RoadmapBuilder(configuration: .init(restWeekdays: [1, 7]))
        let blueprint = builder.build(graph: chainGraph(), masteries: [:],
                                      startingAt: start, calendar: calendar)

        for day in blueprint.days {
            let weekday = Int(day.dateKey.value) // placeholder to keep the loop honest
            _ = weekday
            if day.isRest { #expect(day.items.isEmpty) }
        }
        #expect(blueprint.days.contains { $0.isRest })
        #expect(builder.dailyBudget(weekday: 1) == 0)
        // The weekly target is spread over the five working days, not lost.
        #expect(builder.dailyBudget(weekday: 3) == 60)
    }

    @Test("Work that doesn't fit is reported, not dropped")
    func overflowIsReported() {
        let concepts = (1...40).map { concept(Int64($0), "Concept \($0)", minutes: 60) }
        let blueprint = RoadmapBuilder(configuration: .init(horizonDays: 30, weeklyMinutes: 210))
            .build(graph: ConceptGraph(concepts: concepts, edges: []),
                   masteries: [:], startingAt: start, calendar: calendar)

        #expect(!blueprint.unscheduled.isEmpty)
        #expect(!blueprint.coversWholeSkill)
        #expect(blueprint.rationale.contains("didn't fit"))

        // Nothing is invented and nothing vanishes.
        let scheduled = Set(blueprint.days.flatMap(\.items).compactMap(\.nodeSortOrder))
        #expect(scheduled.isDisjoint(with: Set(blueprint.unscheduled)))
        #expect(scheduled.count + blueprint.unscheduled.count == blueprint.nodes.count)
    }

    @Test("Every scheduled item traces back to exactly one roadmap node")
    func itemsMapToNodes() {
        let blueprint = RoadmapBuilder().build(graph: chainGraph(), masteries: [:],
                                               startingAt: start, calendar: calendar)
        let nodeOrders = Set(blueprint.nodes.map(\.sortOrder))
        let linked = blueprint.days.flatMap(\.items).compactMap(\.nodeSortOrder)

        #expect(Set(linked).isSubset(of: nodeOrders))
        #expect(Set(linked).count == linked.count)   // never scheduled twice
    }

    @Test("Review sessions appear and cover earlier work")
    func reviewIsScheduled() {
        let blueprint = RoadmapBuilder(configuration: .init(horizonDays: 30, reviewEveryDays: 7))
            .build(graph: chainGraph(), masteries: [:], startingAt: start, calendar: calendar)

        let reviews = blueprint.days.flatMap(\.items).filter { $0.kind == .review }
        #expect(!reviews.isEmpty)
        // Reviews are not roadmap nodes; they are generated by the scheduler.
        #expect(reviews.allSatisfy { $0.nodeSortOrder == nil })
        // First on their day, so a day that runs short still gets the review in.
        for day in blueprint.days where day.items.contains(where: { $0.kind == .review }) {
            #expect(day.items.first?.kind == .review)
        }
    }

    @Test("The horizon is honoured exactly")
    func horizonLength() {
        for horizon in [7, 30, 90] {
            let blueprint = RoadmapBuilder(configuration: .init(horizonDays: horizon))
                .build(graph: chainGraph(), masteries: [:], startingAt: start,
                       calendar: calendar)
            #expect(blueprint.days.count == horizon)
            #expect(Set(blueprint.days.map(\.dateKey)).count == horizon)
        }
    }

    @Test("Days come out in calendar order")
    func daysAreOrdered() {
        let blueprint = RoadmapBuilder().build(graph: chainGraph(), masteries: [:],
                                               startingAt: start, calendar: calendar)
        #expect(blueprint.days.map(\.dateKey) == blueprint.days.map(\.dateKey).sorted())
    }

    // MARK: - Degenerate inputs

    @Test("An empty graph produces an empty plan that says why")
    func emptyGraph() {
        let blueprint = RoadmapBuilder().build(graph: ConceptGraph(concepts: [], edges: []),
                                               masteries: [:], startingAt: start,
                                               calendar: calendar)
        #expect(blueprint.nodes.isEmpty)
        #expect(blueprint.days.allSatisfy { $0.items.isEmpty })
        #expect(blueprint.rationale.contains("Nothing left to schedule"))
    }

    @Test("A fully mastered skill schedules nothing rather than busywork")
    func nothingLeftToDo() {
        let masteries = Dictionary(uniqueKeysWithValues: (1...5).map { (Int64($0), mastery(95)) })
        let blueprint = RoadmapBuilder().build(graph: chainGraph(), masteries: masteries,
                                               startingAt: start, calendar: calendar)
        #expect(blueprint.nodes.isEmpty)
        #expect(blueprint.scheduledMinutes == 0)
    }

    @Test("A zero-minute week produces rest days, not a broken plan")
    func zeroBudget() {
        let blueprint = RoadmapBuilder(configuration: .init(weeklyMinutes: 0))
            .build(graph: chainGraph(), masteries: [:], startingAt: start, calendar: calendar)

        #expect(blueprint.days.allSatisfy { $0.items.isEmpty })
        #expect(blueprint.unscheduled.count == blueprint.nodes.count)
    }

    @Test("The rationale names the starting concept and the totals")
    func rationaleIsUseful() {
        let blueprint = RoadmapBuilder().build(graph: chainGraph(), masteries: [:],
                                               startingAt: start, calendar: calendar)
        // The T0 path still owes the user an explanation — `roadmap.rationale_md` is not
        // optional just because no model was involved.
        #expect(blueprint.rationale.contains("Arrays"))
        #expect(blueprint.rationale.contains("5 concepts"))
        #expect(blueprint.rationale.contains("checkpoint"))
    }
}
