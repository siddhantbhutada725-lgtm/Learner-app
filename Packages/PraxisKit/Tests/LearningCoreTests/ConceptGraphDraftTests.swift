import Testing
import Foundation
@testable import LearningCore

@Suite("ConceptGraphNormalizer")
struct ConceptGraphNormalizerTests {
    private let normalizer = ConceptGraphNormalizer()

    private func concept(_ name: String, minutes: Int = 30) -> ConceptGraphDraft.DraftConcept {
        .init(name: name, summary: "about \(name)", estimatedMinutes: minutes)
    }

    private func edge(_ from: String, _ to: String,
                      kind: EdgeKind = .prerequisite,
                      weight: Double = 1.0) -> ConceptGraphDraft.DraftEdge {
        .init(from: from, to: to, kind: kind, weight: weight)
    }

    // MARK: - Names

    @Test("Names are trimmed and internal whitespace collapsed")
    func normalisesNames() {
        let draft = normalizer.normalize(
            concepts: [concept("  Binary   Search  ")], edges: [])
        #expect(draft.concepts.map(\.name) == ["Binary Search"])
    }

    @Test("A nameless concept is dropped and reported")
    func dropsUnnamed() {
        let draft = normalizer.normalize(concepts: [concept("   "), concept("Arrays")],
                                         edges: [])
        #expect(draft.concepts.map(\.name) == ["Arrays"])
        #expect(draft.repairs.contains(.droppedUnnamedConcept))
    }

    @Test("Estimates are clamped to something a session could hold")
    func clampsMinutes() {
        let draft = normalizer.normalize(
            concepts: [concept("Tiny", minutes: 0), concept("Huge", minutes: 9999)], edges: [])
        #expect(draft.concepts.map(\.estimatedMinutes) == [5, 240])
    }

    // MARK: - Dedup

    @Test("Case and punctuation variants collapse to one concept")
    func dedupesVariants() {
        let draft = normalizer.normalize(concepts: [
            concept("Binary Search"), concept("binary search"), concept("Binary-Search!"),
        ], edges: [])

        #expect(draft.concepts.count == 1)
        #expect(draft.concepts[0].name == "Binary Search")
        #expect(draft.repairs.filter {
            if case .droppedDuplicateConcept = $0 { return true }; return false
        }.count == 2)
    }

    @Test("Genuinely different concepts with similar names both survive")
    func doesNotOverMerge() {
        // The failure that matters: merging these loses a concept *and* its prerequisites,
        // invisibly. A near-duplicate left behind costs one manual merge.
        let draft = normalizer.normalize(concepts: [
            concept("Binary search"), concept("Binary search trees"),
            concept("Hash tables"), concept("Hash functions"),
        ], edges: [])
        #expect(draft.concepts.count == 4)
    }

    @Test("Concepts the skill already has are skipped, not duplicated")
    func skipsExisting() {
        let draft = normalizer.normalize(
            concepts: [concept("Arrays"), concept("Sorting")],
            edges: [edge("Arrays", "Sorting")],
            existing: ["arrays"])

        #expect(draft.concepts.map(\.name) == ["Sorting"])
        #expect(draft.repairs.contains(.droppedExistingConcept(name: "Arrays")))
        // The edge referenced a real, pre-existing concept — but it isn't in this draft, so
        // it cannot be drawn here.
        #expect(draft.edges.isEmpty)
    }

    // MARK: - Edges

    @Test("Edges are matched to concepts regardless of spelling")
    func resolvesEdgesLoosely() {
        let draft = normalizer.normalize(
            concepts: [concept("Arrays"), concept("Binary Search")],
            edges: [edge("arrays", "binary-search")])

        #expect(draft.edges.count == 1)
        #expect(draft.edges[0].from == "Arrays")
        #expect(draft.edges[0].to == "Binary Search")
    }

    @Test("An edge naming a concept that isn't in the graph is dropped and reported")
    func dropsDanglingEdges() {
        let draft = normalizer.normalize(
            concepts: [concept("Arrays")],
            edges: [edge("Arrays", "Dijkstra")])

        #expect(draft.edges.isEmpty)
        #expect(draft.repairs.contains(.droppedUnresolvableEdge(from: "Arrays", to: "Dijkstra")))
    }

    @Test("Self-edges and repeats are dropped")
    func dropsSelfAndDuplicateEdges() {
        let draft = normalizer.normalize(
            concepts: [concept("Arrays"), concept("Sorting")],
            edges: [edge("Arrays", "Arrays"), edge("Arrays", "Sorting"),
                    edge("arrays", "sorting")])

        #expect(draft.edges.count == 1)
        #expect(draft.repairs.contains(.droppedSelfEdge(name: "Arrays")))
        #expect(draft.repairs.contains(.droppedDuplicateEdge(from: "Arrays", to: "Sorting")))
    }

    @Test("The same pair may appear once per edge kind")
    func keepsDistinctKinds() {
        let draft = normalizer.normalize(
            concepts: [concept("A"), concept("B")],
            edges: [edge("A", "B", kind: .prerequisite), edge("A", "B", kind: .related)])
        #expect(draft.edges.count == 2)
    }

    @Test("Weights are clamped into range")
    func clampsWeights() {
        let draft = normalizer.normalize(
            concepts: [concept("A"), concept("B"), concept("C")],
            edges: [edge("A", "B", weight: 50), edge("A", "C", weight: -3)])
        #expect(draft.edges.map(\.weight).sorted() == [0.1, 1.0])
    }

    // MARK: - Cycles (FR-KNW-05)

    @Test("A cycle is broken at its weakest edge and reported")
    func breaksCycles() {
        let draft = normalizer.normalize(
            concepts: [concept("A"), concept("B"), concept("C")],
            edges: [edge("A", "B", weight: 1.0),
                    edge("B", "C", weight: 0.9),
                    edge("C", "A", weight: 0.2)])   // weakest link in the loop

        #expect(draft.edges.count == 2)
        #expect(!draft.edges.contains { $0.from == "C" && $0.to == "A" })
        #expect(draft.repairs.contains(.brokeCycle(from: "C", to: "A")))
    }

    @Test("The repaired graph is genuinely acyclic and orderable")
    func repairedGraphSorts() {
        let draft = normalizer.normalize(
            concepts: [concept("A"), concept("B"), concept("C"), concept("D")],
            edges: [edge("A", "B"), edge("B", "C"), edge("C", "D"),
                    edge("D", "B", weight: 0.3), edge("C", "A", weight: 0.2)])

        let order = draft.topologicalNames()
        #expect(order.count == 4)

        // Every surviving prerequisite edge must point forwards in the order.
        let position = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        for edge in draft.edges where edge.kind.constrainsOrder {
            #expect(position[edge.from]! < position[edge.to]!)
        }
    }

    @Test("Every repair carries a sentence the user can act on")
    func repairsExplainThemselves() {
        let draft = normalizer.normalize(
            concepts: [concept("A"), concept("a"), concept("B")],
            edges: [edge("A", "Nope"), edge("B", "B")])

        #expect(!draft.repairs.isEmpty)
        for repair in draft.repairs {
            #expect(!repair.describedForUser.isEmpty)
        }
    }

    // MARK: - Bounds and degenerate input

    @Test("An oversized generation is capped")
    func capsSize() {
        let normalizer = ConceptGraphNormalizer(maximumConcepts: 5)
        let draft = normalizer.normalize(
            concepts: (1...20).map { concept("Concept \($0)") }, edges: [])
        #expect(draft.concepts.count == 5)
    }

    @Test("Empty input produces an empty draft rather than an error")
    func handlesEmpty() {
        let draft = normalizer.normalize(concepts: [], edges: [])
        #expect(draft.isEmpty)
        #expect(draft.edges.isEmpty)
    }

    @Test("Normalisation is deterministic")
    func deterministic() {
        let concepts = [concept("Arrays"), concept("arrays "), concept("Sorting")]
        let edges = [edge("Arrays", "Sorting"), edge("Sorting", "Arrays")]

        let first = normalizer.normalize(concepts: concepts, edges: edges)
        let second = normalizer.normalize(concepts: concepts, edges: edges)
        #expect(first == second)
    }

    @Test("Similarity is symmetric and bounded")
    func similarityBasics() {
        #expect(ConceptGraphNormalizer.similarity("abc", "abc") == 1)
        #expect(ConceptGraphNormalizer.similarity("", "abc") == 0)
        #expect(ConceptGraphNormalizer.similarity("kitten", "sitting")
                == ConceptGraphNormalizer.similarity("sitting", "kitten"))
    }
}
