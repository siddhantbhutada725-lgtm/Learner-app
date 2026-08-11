import Testing
import Foundation
@testable import LearningCore

@Suite("Mastery")
struct MasteryTests {
    private let calculator = MasteryCalculator()
    private let now = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01

    @Test("Nothing known scores zero")
    func emptyIsZero() {
        #expect(Mastery.unknown.score == 0)
        #expect(!Mastery.unknown.isReliable)
    }

    @Test("The composite is exactly its weighted components")
    func compositeMatchesComponents() {
        let mastery = Mastery(theta: 1300, retention: 0.8, coverage: 0.5,
                              recency: 0.9, evidenceCount: 20)
        let components = mastery.components(cardCount: 3, subtopicsProbed: 2,
                                            subtopicsTotal: 4, daysSincePractice: 5)
        let summed = components.reduce(0) { $0 + $1.contribution }

        // If these ever diverge, the UI is showing a decomposition that doesn't add up to
        // the number next to it — which is worse than showing no decomposition at all.
        #expect(abs(mastery.score - summed) < 1e-9)
    }

    @Test("Ability is clamped to the usable Elo range")
    func abilityClamping() {
        #expect(Mastery(theta: 500).normalisedAbility == 0)
        #expect(Mastery(theta: 2500).normalisedAbility == 1)
        #expect(abs(Mastery(theta: 1300).normalisedAbility - 0.5) < 1e-9)
    }

    @Test("Recency decays and never goes negative")
    func recencyDecay() {
        let fresh = calculator.compute(theta: 1200, thetaSE: 100, evidenceCount: 10,
                                       retention: 0, subtopicsProbed: 0, subtopicsTotal: 0,
                                       lastPractised: now, now: now)
        #expect(abs(fresh.recency - 1) < 1e-9)

        let stale = calculator.compute(theta: 1200, thetaSE: 100, evidenceCount: 10,
                                       retention: 0, subtopicsProbed: 0, subtopicsTotal: 0,
                                       lastPractised: now.addingTimeInterval(-45 * 86_400),
                                       now: now)
        #expect(abs(stale.recency - exp(-1)) < 0.001)

        let ancient = calculator.compute(theta: 1200, thetaSE: 100, evidenceCount: 10,
                                         retention: 0, subtopicsProbed: 0, subtopicsTotal: 0,
                                         lastPractised: now.addingTimeInterval(-3650 * 86_400),
                                         now: now)
        #expect(ancient.recency >= 0)
    }

    @Test("Never practised scores zero recency, not full")
    func neverPractisedIsNotFresh() {
        let mastery = calculator.compute(theta: 1200, thetaSE: 400, evidenceCount: 0,
                                         retention: 0, subtopicsProbed: 0, subtopicsTotal: 0,
                                         lastPractised: nil, now: now)
        #expect(mastery.recency == 0)
    }

    @Test("Coverage is a capped fraction")
    func coverage() {
        let partial = calculator.compute(theta: 1200, thetaSE: 100, evidenceCount: 5,
                                         retention: 0, subtopicsProbed: 2, subtopicsTotal: 8,
                                         lastPractised: nil, now: now)
        #expect(abs(partial.coverage - 0.25) < 1e-9)

        let over = calculator.compute(theta: 1200, thetaSE: 100, evidenceCount: 5,
                                      retention: 0, subtopicsProbed: 12, subtopicsTotal: 8,
                                      lastPractised: nil, now: now)
        #expect(over.coverage == 1)
    }

    @Test("Reliability needs enough evidence and real measurement")
    func reliability() {
        #expect(!Mastery(evidenceCount: 7).isReliable)
        #expect(Mastery(evidenceCount: 8).isReliable)
        // Elo at small n swings wildly, so a propagated guess is never "reliable" no matter
        // how much evidence sits behind the concept it was inferred from.
        #expect(!Mastery(evidenceCount: 50, isPropagated: true).isReliable)
    }

    @Test("A propagated estimate never exceeds its weakest prerequisite")
    func propagationIsBoundedByWeakestLink() {
        // The rule that protects trust: being strong at arrays must not make the system
        // claim you're strong at Dijkstra.
        let graph = GraphFixture.dsa
        let measured: [Int64: Mastery] = [
            1: Mastery(theta: 1700, evidenceCount: 30),   // Arrays — strong
            4: Mastery(theta: 1100, evidenceCount: 20),   // Graphs — weak
        ]

        let propagated = calculator.propagate(measured: measured, graph: graph)

        let bfs = try! #require(propagated[5])
        #expect(bfs.isPropagated)
        #expect(bfs.theta <= 1100)
        #expect(bfs.thetaSE >= 300)

        // And it keeps attenuating downstream rather than recovering.
        let dijkstra = try! #require(propagated[7])
        #expect(dijkstra.theta <= bfs.theta)
    }

    @Test("Propagation never overwrites a measurement")
    func propagationPreservesMeasurements() {
        let graph = GraphFixture.dsa
        let measured: [Int64: Mastery] = [
            1: Mastery(theta: 1700, evidenceCount: 30),
            7: Mastery(theta: 900, evidenceCount: 12),    // measured, and low
        ]
        let propagated = calculator.propagate(measured: measured, graph: graph)

        #expect(propagated[7]?.theta == 900)
        #expect(propagated[7]?.isPropagated == false)
    }

    @Test("Concepts with no measured prerequisites stay unknown")
    func propagationNeedsEvidence() {
        let graph = GraphFixture.dsa
        let propagated = calculator.propagate(measured: [:], graph: graph)
        // Inventing estimates from nothing is exactly the confident-and-wrong behaviour the
        // whole design is trying to avoid.
        #expect(propagated.isEmpty)
    }

    @Test("Propagation terminates on a cyclic graph instead of hanging")
    func propagationSurvivesCycles() {
        let graph = ConceptGraph(
            concepts: [GraphFixture.concept(1, "A"), GraphFixture.concept(2, "B")],
            edges: [GraphFixture.edge(1, 2), GraphFixture.edge(2, 1)]
        )
        let measured: [Int64: Mastery] = [1: Mastery(theta: 1400, evidenceCount: 10)]
        let result = calculator.propagate(measured: measured, graph: graph)
        #expect(result[1]?.theta == 1400)
    }
}

@Suite("Bottleneck analysis")
struct BottleneckTests {
    private let analyzer = BottleneckAnalyzer()

    @Test("The concept gating the most is ranked first")
    func findsTheObviousBottleneck() {
        // ShortestPaths gates Dijkstra, BellmanFord and A*. Everything upstream of it is
        // already strong, so it is unambiguously the thing to fix.
        let graph = GraphFixture.dsa
        let masteries: [Int64: Mastery] = [
            1: Mastery(theta: 1700, evidenceCount: 30),
            2: Mastery(theta: 1650, evidenceCount: 25),
            3: Mastery(theta: 1600, evidenceCount: 20),
            4: Mastery(theta: 1600, evidenceCount: 20),
            5: Mastery(theta: 1550, evidenceCount: 18),
            6: Mastery(theta: 950, evidenceCount: 6),     // ShortestPaths — weak
        ]

        let ranked = analyzer.rank(graph: graph, masteries: masteries)
        #expect(ranked.first?.id == 6)
        #expect(ranked.first?.blockedCount == 3)
        #expect(ranked.first?.downstreamCount == 3)
    }

    @Test("A weak leaf loses to a weak bottleneck")
    func leavesRankBelowBlockers() {
        let graph = GraphFixture.dsa
        let masteries: [Int64: Mastery] = [
            1: Mastery(theta: 1700, evidenceCount: 30),
            2: Mastery(theta: 1650, evidenceCount: 25),
            4: Mastery(theta: 1600, evidenceCount: 20),
            5: Mastery(theta: 1550, evidenceCount: 18),
            6: Mastery(theta: 950, evidenceCount: 6),     // blocks three
            3: Mastery(theta: 900, evidenceCount: 6),     // equally weak, blocks nothing
        ]

        let ranked = analyzer.rank(graph: graph, masteries: masteries)
        let shortestPaths = ranked.firstIndex { $0.id == 6 }!
        let binarySearch = ranked.firstIndex { $0.id == 3 }!
        #expect(shortestPaths < binarySearch)
    }

    @Test("Effort is part of the ranking, not just impact")
    func priorityAccountsForEffort() {
        // Same unlock value, very different cost to fix.
        let cheap = GraphFixture.concept(1, "Cheap", minutes: 20)
        let dear = GraphFixture.concept(2, "Expensive", minutes: 600)
        let graph = ConceptGraph(
            concepts: [cheap, dear, GraphFixture.concept(3, "X"), GraphFixture.concept(4, "Y")],
            edges: [GraphFixture.edge(1, 3), GraphFixture.edge(2, 4)]
        )

        let ranked = analyzer.rank(graph: graph, masteries: [:])
        #expect(ranked.first?.id == 1)
    }

    @Test("Mastered concepts are not bottlenecks")
    func masteredExcluded() {
        let graph = GraphFixture.dsa
        let masteries = Dictionary(uniqueKeysWithValues: (1...9).map {
            (Int64($0), Mastery(theta: 1800, retention: 1, coverage: 1,
                                recency: 1, evidenceCount: 40))
        })
        #expect(analyzer.rank(graph: graph, masteries: masteries).isEmpty)
        #expect(analyzer.primary(graph: graph, masteries: masteries) == nil)
    }

    @Test("Excluded concepts are never ranked")
    func excludedConceptsIgnored() {
        let graph = ConceptGraph(
            concepts: [GraphFixture.concept(1, "A", state: .notRelevant),
                       GraphFixture.concept(2, "B")],
            edges: [GraphFixture.edge(1, 2)]
        )
        #expect(!analyzer.rank(graph: graph, masteries: [:]).contains { $0.id == 1 })
    }

    @Test("No clear leader means no bottleneck is claimed")
    func refusesToInventABottleneck() {
        // Two identical branches. Naming either one would be arbitrary, so Today says
        // nothing rather than manufacturing a recommendation.
        let graph = ConceptGraph(
            concepts: (1...4).map { GraphFixture.concept(Int64($0), "C\($0)") },
            edges: [GraphFixture.edge(1, 2), GraphFixture.edge(3, 4)]
        )
        #expect(analyzer.primary(graph: graph, masteries: [:]) == nil)
    }

    @Test("Ranking is stable between runs")
    func stableOrdering() {
        let graph = GraphFixture.dsa
        let a = analyzer.rank(graph: graph, masteries: [:]).map(\.id)
        let b = analyzer.rank(graph: graph, masteries: [:]).map(\.id)
        #expect(a == b)
    }

    @Test("The explanation names real numbers from the graph")
    func explanationIsCheckable() {
        // ShortestPaths only becomes a candidate once its own prerequisites are met —
        // otherwise it is a symptom, not a bottleneck.
        let masteries: [Int64: Mastery] = [
            1: Mastery(theta: 1700, evidenceCount: 30),
            4: Mastery(theta: 1600, evidenceCount: 20),
            5: Mastery(theta: 1550, evidenceCount: 18),
            6: Mastery(theta: 950, evidenceCount: 6),
        ]
        let score = try! #require(
            analyzer.rank(graph: GraphFixture.dsa, masteries: masteries).first { $0.id == 6 }
        )
        let text = score.explanation(name: "Shortest paths")
        #expect(text.contains("3 downstream"))
        #expect(text.contains("2.5h"))
    }

    @Test("A concept behind an unmet prerequisite is never the bottleneck")
    func lockedConceptsAreNotBottlenecks() {
        // Dijkstra is weak and blocks nothing you can reach. Pointing at it would send you
        // at work you cannot start; the thing to fix is what gates it.
        let masteries: [Int64: Mastery] = [
            1: Mastery(theta: 1700, evidenceCount: 30),
            2: Mastery(theta: 1650, evidenceCount: 25),
            3: Mastery(theta: 1600, evidenceCount: 20),
            4: Mastery(theta: 1600, evidenceCount: 20),
            5: Mastery(theta: 1550, evidenceCount: 18),
            6: Mastery(theta: 950, evidenceCount: 6),
        ]
        let ranked = analyzer.rank(graph: GraphFixture.dsa, masteries: masteries)
        #expect(!ranked.contains { $0.id == 7 })
        #expect(analyzer.primary(graph: GraphFixture.dsa, masteries: masteries)?.id == 6)
    }
}
