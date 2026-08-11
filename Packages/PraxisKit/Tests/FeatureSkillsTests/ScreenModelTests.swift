import Testing
import Foundation
import LearningCore
@testable import FeatureSkills

/// The screens are pure functions of a model, so what they will render is testable without
/// rendering anything. That matters more than usual here: the GUI launch is broken on this
/// machine, and these assertions are what stand in for looking at the window.
private enum Fixture {
    static func concept(_ id: Int64, _ name: String, minutes: Int = 30,
                        state: ConceptUserState = .normal) -> Concept {
        Concept(id: id, uuid: UUID(), skillID: 1, name: name,
                estimatedMinutes: minutes, userState: state)
    }

    static func edge(_ from: Int64, _ to: Int64) -> ConceptEdge {
        ConceptEdge(fromID: from, toID: to)
    }

    static let skill = Skill(id: 1, uuid: UUID(), domainID: 1, name: "DSA",
                             goal: "Interview depth")

    /// Arrays → Graphs → ShortestPaths → {Dijkstra, Bellman-Ford}
    static var graph: ConceptGraph {
        ConceptGraph(
            concepts: [concept(1, "Arrays"), concept(2, "Graphs"),
                       concept(3, "Shortest paths", minutes: 150),
                       concept(4, "Dijkstra"), concept(5, "Bellman-Ford")],
            edges: [edge(1, 2), edge(2, 3), edge(3, 4), edge(3, 5)]
        )
    }

    static var masteries: [Int64: Mastery] {
        [1: Mastery(theta: 1700, evidenceCount: 30),
         2: Mastery(theta: 1600, evidenceCount: 20),
         3: Mastery(theta: 950, evidenceCount: 6)]
    }
}

@Suite("Skill overview model")
struct SkillOverviewModelTests {

    private func model(masteries: [Int64: Mastery] = Fixture.masteries) -> SkillOverviewModel {
        SkillOverviewModel(skill: Fixture.skill, graph: Fixture.graph, masteries: masteries)
    }

    @Test("Concepts are grouped by depth, foundations first")
    func grouping() {
        let groups = model().groups
        #expect(groups.map(\.title) == ["Foundations", "Layer 2", "Layer 3", "Layer 4"])
        #expect(groups[0].rows.map(\.concept.name) == ["Arrays"])
        #expect(groups[3].rows.map(\.concept.name) == ["Bellman-Ford", "Dijkstra"])
    }

    @Test("Locked rows name what is blocking them")
    func lockedRows() {
        let dijkstra = try! #require(model().row(for: 4))
        #expect(dijkstra.isLocked)
        #expect(dijkstra.blockedBy == ["Shortest paths"])

        let arrays = try! #require(model().row(for: 1))
        #expect(!arrays.isLocked)
        #expect(arrays.blockedBy.isEmpty)
    }

    @Test("Rows report how much they unlock")
    func unlockCounts() {
        #expect(model().row(for: 3)?.unlocksCount == 2)
        #expect(model().row(for: 4)?.unlocksCount == 0)
    }

    @Test("The bottleneck is surfaced with a checkable sentence")
    func bottleneck() {
        let model = model()
        #expect(model.bottleneck?.id == 3)
        let explanation = try! #require(model.bottleneckExplanation)
        #expect(explanation.contains("Shortest paths"))
        #expect(explanation.contains("2 downstream"))
    }

    @Test("A brand-new skill points at the foundation, not at nothing")
    func freshSkillStartsAtTheRoot() {
        // With nothing measured, Arrays is the only concept that isn't locked, and it gates
        // everything else. "Start here" is the correct answer, not "no idea".
        let fresh = model(masteries: [:])
        #expect(fresh.bottleneck?.id == 1)
        #expect(fresh.bottleneckExplanation?.contains("Arrays") == true)

        // But the header must still say "not assessed" rather than claiming 0%.
        #expect(!fresh.summary.hasAnyEvidence)
    }

    @Test("Symmetric branches produce no bottleneck rather than an arbitrary pick")
    func refusesToInventABottleneck() {
        // Two identical, independent chains. Naming either would be a coin flip dressed up
        // as advice.
        let graph = ConceptGraph(
            concepts: [Fixture.concept(1, "A"), Fixture.concept(2, "B"),
                       Fixture.concept(3, "C"), Fixture.concept(4, "D")],
            edges: [Fixture.edge(1, 2), Fixture.edge(3, 4)]
        )
        let model = SkillOverviewModel(skill: Fixture.skill, graph: graph, masteries: [:])
        #expect(model.bottleneck == nil)
        #expect(model.bottleneckExplanation == nil)
    }

    @Test("Untouched concepts show a dash, not a zero")
    func unmeasuredConceptsAreNotZero() {
        // A fresh skill reading "0%" across the board says "you failed"; it should say
        // "nothing measured".
        let model = model(masteries: [:])
        #expect(model.summary.averageMastery == 0)
        #expect(!model.summary.hasAnyEvidence)
        #expect(model.rows.allSatisfy { !$0.mastery.hasAbilityData })
    }

    @Test("Thin evidence is flagged as a rough estimate")
    func roughEstimateFlag() {
        // Six attempts is not nothing, but it is not a claim either.
        let shortestPaths = try! #require(model().row(for: 3))
        #expect(shortestPaths.mastery.evidenceCount == 6)
        #expect(shortestPaths.showsRoughEstimate)

        let arrays = try! #require(model().row(for: 1))
        #expect(!arrays.showsRoughEstimate)
    }

    @Test("Weakest excludes locked concepts, strongest requires evidence")
    func weakAndStrong() {
        let measured = model()

        // Dijkstra is weaker than Shortest paths, but it is locked behind it — offering it
        // would send you at work you cannot start.
        #expect(measured.weakest().map(\.concept.name) == ["Shortest paths"])
        #expect(measured.strongest().map(\.concept.name) == ["Arrays", "Graphs", "Shortest paths"])
        #expect(model(masteries: [:]).strongest().isEmpty)
    }

    @Test("The summary counts mastered concepts at the stated threshold")
    func summaryCounts() {
        let model = model()
        #expect(model.summary.conceptCount == 5)
        // Arrays 90, Graphs 80 — both ≥ 70. Shortest paths 15 is not.
        #expect(model.summary.masteredCount == 2)
    }

    @Test("An empty skill renders without crashing")
    func emptySkill() {
        let model = SkillOverviewModel(skill: Fixture.skill,
                                       graph: ConceptGraph(concepts: [], edges: []),
                                       masteries: [:])
        #expect(model.rows.isEmpty)
        #expect(model.groups.isEmpty)
        #expect(model.bottleneck == nil)
        #expect(model.summary.conceptCount == 0)
    }
}

@Suite("Concept detail model")
struct ConceptDetailModelTests {

    private func detail(_ id: Int64, cards: Int = 0, subtopics: (Int, Int) = (0, 0),
                        days: Double? = nil) throws -> ConceptDetailModel {
        try ConceptDetailModel(conceptID: id, graph: Fixture.graph,
                               masteries: Fixture.masteries, cardCount: cards,
                               subtopicsProbed: subtopics.0, subtopicsTotal: subtopics.1,
                               daysSincePractice: days)
    }

    @Test("Prerequisites and unlocks are both listed")
    func relationships() throws {
        let model = try detail(3)
        #expect(model.prerequisites.map(\.name) == ["Graphs"])
        #expect(model.unlocks.map(\.name) == ["Dijkstra", "Bellman-Ford"])
    }

    @Test("Unmet prerequisites are identified, not just listed")
    func blockers() throws {
        let dijkstra = try detail(4)
        #expect(dijkstra.isLocked)
        #expect(dijkstra.blockedBy.map(\.name) == ["Shortest paths"])

        let graphs = try detail(2)
        #expect(!graphs.isLocked)
        #expect(graphs.blockedBy.isEmpty)
    }

    @Test("Components always reconcile with the score shown beside them")
    func componentsReconcile() throws {
        // This is the honesty rule made mechanical: a decomposition that doesn't add up is
        // worse than no decomposition.
        for id in [1, 3, 4] as [Int64] {
            let model = try detail(id, cards: 3, subtopics: (2, 4), days: 12)
            let summed = model.components.reduce(0) { $0 + $1.contribution }
            #expect(abs(model.mastery.score - summed) < 1e-9, "component sum mismatch for \(id)")
        }
    }

    @Test("Components with no data are marked excluded, not scored zero")
    func unavailableComponents() throws {
        let model = try detail(1)   // no cards, no subtopics, never practised
        let byID = Dictionary(uniqueKeysWithValues: model.components.map { ($0.id, $0) })

        #expect(byID["ability"]?.isAvailable == true)
        #expect(byID["retention"]?.isAvailable == false)
        #expect(byID["coverage"]?.isAvailable == false)
        #expect(byID["recency"]?.isAvailable == false)
        #expect(byID["retention"]?.contribution == 0)

        // Ability is the only thing measured, so it carries the whole score.
        #expect(abs((byID["ability"]?.weight ?? 0) - 1) < 1e-9)
    }

    @Test("Thin, absent, and inferred evidence each get their own caveat")
    func caveats() throws {
        #expect(try detail(3).caveat?.contains("rough estimate") == true)
        #expect(try detail(4).caveat == "Nothing measured yet.")
        #expect(try detail(1).caveat == nil)

        let propagated = try ConceptDetailModel(
            conceptID: 4, graph: Fixture.graph,
            masteries: [4: Mastery(theta: 1100, isPropagated: true)]
        )
        #expect(propagated.caveat?.contains("Inferred from prerequisites") == true)
    }

    @Test("A missing concept throws instead of rendering nonsense")
    func missingConcept() {
        #expect(throws: ConceptDetailModel.Failure.notFound) {
            try ConceptDetailModel(conceptID: 999, graph: Fixture.graph, masteries: [:])
        }
    }
}
