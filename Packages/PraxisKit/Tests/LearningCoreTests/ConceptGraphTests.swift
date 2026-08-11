import Testing
import Foundation
@testable import LearningCore

/// Builds small graphs whose right answer is obvious by inspection.
enum GraphFixture {
    static func concept(_ id: Int64, _ name: String, minutes: Int = 30,
                        state: ConceptUserState = .normal) -> Concept {
        Concept(id: id, uuid: UUID(), skillID: 1, name: name,
                estimatedMinutes: minutes, userState: state)
    }

    static func edge(_ from: Int64, _ to: Int64, weight: Double = 1,
                     kind: EdgeKind = .prerequisite) -> ConceptEdge {
        ConceptEdge(fromID: from, toID: to, kind: kind, weight: weight)
    }

    /// A ─▶ B ─▶ D
    ///  └─▶ C ─┘
    static var diamond: ConceptGraph {
        ConceptGraph(
            concepts: [concept(1, "A"), concept(2, "B"), concept(3, "C"), concept(4, "D")],
            edges: [edge(1, 2), edge(1, 3), edge(2, 4), edge(3, 4)]
        )
    }

    /// Arrays ─▶ Sorting ─▶ BinarySearch
    /// Arrays ─▶ Graphs ─▶ BFS ─▶ ShortestPaths ─▶ {Dijkstra, BellmanFord, AStar}
    /// ShortestPaths is the obvious bottleneck: three things sit directly behind it.
    static var dsa: ConceptGraph {
        ConceptGraph(
            concepts: [
                concept(1, "Arrays"), concept(2, "Sorting"), concept(3, "BinarySearch"),
                concept(4, "Graphs"), concept(5, "BFS"), concept(6, "ShortestPaths", minutes: 150),
                concept(7, "Dijkstra"), concept(8, "BellmanFord"), concept(9, "AStar"),
            ],
            edges: [
                edge(1, 2), edge(2, 3), edge(1, 4), edge(4, 5),
                edge(5, 6), edge(6, 7), edge(6, 8), edge(6, 9),
            ]
        )
    }
}

@Suite("Concept graph")
struct ConceptGraphTests {

    @Test("Topological order puts every prerequisite before what it unlocks")
    func topologicalOrder() throws {
        let graph = GraphFixture.dsa
        let order = try graph.topologicalOrder()
        #expect(order.count == 9)

        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        for edge in graph.edges where edge.kind.constrainsOrder {
            #expect(position[edge.fromID]! < position[edge.toID]!,
                    "\(edge.fromID) must come before \(edge.toID)")
        }
    }

    @Test("Ordering is stable across calls")
    func orderingIsDeterministic() throws {
        // An unstable order would make roadmaps reshuffle between launches for no reason.
        let graph = GraphFixture.dsa
        let a = try graph.topologicalOrder()
        let b = try graph.topologicalOrder()
        #expect(a == b)
    }

    @Test("A cycle is detected rather than ordered")
    func cycleThrows() {
        let graph = ConceptGraph(
            concepts: [GraphFixture.concept(1, "A"), GraphFixture.concept(2, "B"),
                       GraphFixture.concept(3, "C")],
            edges: [GraphFixture.edge(1, 2), GraphFixture.edge(2, 3), GraphFixture.edge(3, 1)]
        )
        #expect(graph.hasCycle)
        #expect(throws: ConceptGraph.GraphError.self) { try graph.topologicalOrder() }
    }

    @Test("Cycle breaking removes the weakest edge, not an arbitrary one")
    func cycleBreakingPicksWeakest() {
        let graph = ConceptGraph(
            concepts: [GraphFixture.concept(1, "A"), GraphFixture.concept(2, "B"),
                       GraphFixture.concept(3, "C")],
            edges: [
                GraphFixture.edge(1, 2, weight: 1.0),
                GraphFixture.edge(2, 3, weight: 0.3),   // least confident link
                GraphFixture.edge(3, 1, weight: 0.9),
            ]
        )

        let removed = graph.cyclicEdges()
        #expect(removed.count == 1)
        #expect(removed.first?.fromID == 2)
        #expect(removed.first?.toID == 3)

        // And removing it actually fixes the graph.
        let repaired = ConceptGraph(
            concepts: Array(graph.concepts.values),
            edges: graph.edges.filter { !removed.contains($0) }
        )
        #expect(!repaired.hasCycle)
        #expect(throws: Never.self) { try repaired.topologicalOrder() }
    }

    @Test("A self-loop is a cycle")
    func selfLoop() {
        let graph = ConceptGraph(concepts: [GraphFixture.concept(1, "A")],
                                 edges: [GraphFixture.edge(1, 1)])
        #expect(graph.hasCycle)
        #expect(graph.cyclicEdges().count == 1)
    }

    @Test("Two independent cycles are both broken")
    func multipleCycles() {
        let graph = ConceptGraph(
            concepts: (1...6).map { GraphFixture.concept(Int64($0), "C\($0)") },
            edges: [
                GraphFixture.edge(1, 2), GraphFixture.edge(2, 3), GraphFixture.edge(3, 1, weight: 0.2),
                GraphFixture.edge(4, 5), GraphFixture.edge(5, 6), GraphFixture.edge(6, 4, weight: 0.1),
            ]
        )
        let removed = graph.cyclicEdges()
        #expect(removed.count == 2)

        let repaired = ConceptGraph(concepts: Array(graph.concepts.values),
                                    edges: graph.edges.filter { !removed.contains($0) })
        #expect(!repaired.hasCycle)
    }

    @Test("Only prerequisite edges constrain ordering")
    func relatedEdgesDoNotOrder() throws {
        // A `related` cycle is fine — relatedness is symmetric and says nothing about order.
        let graph = ConceptGraph(
            concepts: [GraphFixture.concept(1, "A"), GraphFixture.concept(2, "B")],
            edges: [GraphFixture.edge(1, 2, kind: .related),
                    GraphFixture.edge(2, 1, kind: .related)]
        )
        #expect(!graph.hasCycle)
        #expect(try graph.topologicalOrder().count == 2)
    }

    @Test("Depth is one more than the deepest prerequisite")
    func depths() {
        let depths = GraphFixture.dsa.depths()
        #expect(depths[1] == 0)   // Arrays
        #expect(depths[2] == 1)   // Sorting
        #expect(depths[3] == 2)   // BinarySearch
        #expect(depths[6] == 3)   // ShortestPaths: Arrays → Graphs → BFS → here
        #expect(depths[7] == 4)   // Dijkstra
    }

    @Test("Diamond depth follows the longest path, not the shortest")
    func diamondDepth() {
        let depths = GraphFixture.diamond.depths()
        #expect(depths[4] == 2)
    }

    @Test("Prerequisites are direct or transitive on request")
    func prerequisites() {
        let graph = GraphFixture.dsa
        #expect(graph.prerequisites(of: 7) == [6])
        #expect(graph.prerequisites(of: 7, transitive: true) == [1, 4, 5, 6])
        #expect(graph.prerequisites(of: 1).isEmpty)
    }

    @Test("Downstream reports shortest hop distance")
    func downstream() {
        let downstream = GraphFixture.dsa.downstream(of: 6)
        #expect(downstream.map(\.id) == [7, 8, 9])
        #expect(downstream.allSatisfy { $0.distance == 1 })

        let fromBFS = GraphFixture.dsa.downstream(of: 5)
        #expect(fromBFS.count == 4)
        #expect(fromBFS.first { $0.id == 6 }?.distance == 1)
        #expect(fromBFS.first { $0.id == 7 }?.distance == 2)
    }

    @Test("Downstream in a diamond uses the shorter path")
    func downstreamShortestPath() {
        let downstream = GraphFixture.diamond.downstream(of: 1)
        #expect(downstream.first { $0.id == 4 }?.distance == 2)
    }

    @Test("maxDepth bounds the traversal")
    func downstreamDepthLimit() {
        // From Arrays: depth 1 = {Sorting, Graphs}, depth 2 = {BinarySearch, BFS}.
        #expect(GraphFixture.dsa.downstream(of: 1, maxDepth: 2).count == 4)
        #expect(GraphFixture.dsa.downstream(of: 1, maxDepth: 1).count == 2)
        #expect(GraphFixture.dsa.downstream(of: 1).count == 8)
    }

    @Test("A concept is locked until its prerequisites are mastered")
    func unlocking() {
        let graph = GraphFixture.dsa
        var masteries: [Int64: Mastery] = [:]

        #expect(graph.isUnlocked(1, masteries: masteries))     // no prerequisites
        #expect(!graph.isUnlocked(7, masteries: masteries))
        #expect(graph.blockers(for: 7, masteries: masteries) == [6])

        masteries[6] = Mastery(theta: 1500, evidenceCount: 20)
        #expect(graph.isUnlocked(7, masteries: masteries))
        #expect(graph.blockers(for: 7, masteries: masteries).isEmpty)
    }

    @Test("Marking a prerequisite 'known' unlocks what it gates")
    func knownSatisfiesPrerequisite() {
        // The escape hatch matters: without it, importing an accurate graph would leave the
        // user locked out of everything they already know (FR-KNW-08).
        let graph = ConceptGraph(
            concepts: [GraphFixture.concept(1, "A", state: .known), GraphFixture.concept(2, "B")],
            edges: [GraphFixture.edge(1, 2)]
        )
        #expect(graph.isUnlocked(2, masteries: [:]))
        #expect(graph.blockers(for: 2, masteries: [:]).isEmpty)
    }

    @Test("The frontier excludes locked, mastered, and excluded concepts")
    func frontier() {
        let graph = ConceptGraph(
            concepts: [
                GraphFixture.concept(1, "A"),
                GraphFixture.concept(2, "B"),
                GraphFixture.concept(3, "C", state: .notRelevant),
            ],
            edges: [GraphFixture.edge(1, 2)]
        )

        #expect(graph.frontier(masteries: [:]) == [1])      // B locked, C excluded

        let unlocked: [Int64: Mastery] = [1: Mastery(theta: 1500, evidenceCount: 20)]
        #expect(graph.frontier(masteries: unlocked) == [1, 2])
    }

    @Test("Edges pointing outside the graph are dropped, not crashed on")
    func danglingEdges() {
        // The journal and the graph can disagree after a deletion. A dangling edge should
        // degrade a query, never take down a screen.
        let graph = ConceptGraph(
            concepts: [GraphFixture.concept(1, "A")],
            edges: [GraphFixture.edge(1, 999), GraphFixture.edge(999, 1)]
        )
        #expect(graph.edges.isEmpty)
        #expect(try! graph.topologicalOrder() == [1])
    }

    @Test("An empty graph is handled everywhere")
    func emptyGraph() {
        let graph = ConceptGraph(concepts: [], edges: [])
        #expect(graph.isEmpty)
        #expect(try! graph.topologicalOrder().isEmpty)
        #expect(graph.depths().isEmpty)
        #expect(!graph.hasCycle)
        #expect(graph.frontier(masteries: [:]).isEmpty)
    }
}
