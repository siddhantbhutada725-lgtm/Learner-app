import Foundation

/// A generated concept graph, before anything is persisted.
///
/// A model returns concepts and edges keyed by *name*, which is what models are reliable at
/// and what a human can review. Everything that has to be true before those rows can exist —
/// names resolve, no self-edges, no duplicates, no cycles — is enforced here, in pure code,
/// and every repair is reported rather than applied silently.
///
/// Nothing in `UF-02` is persisted until the user accepts it, so this type is also what the
/// review screen renders.
public struct ConceptGraphDraft: Sendable, Equatable {

    public struct DraftConcept: Sendable, Equatable, Identifiable {
        public var id: String { name }
        public var name: String
        public var summary: String?
        public var difficulty: DifficultyBand
        public var estimatedMinutes: Int

        public init(name: String, summary: String? = nil,
                    difficulty: DifficultyBand = .medium, estimatedMinutes: Int = 30) {
            self.name = name; self.summary = summary
            self.difficulty = difficulty; self.estimatedMinutes = estimatedMinutes
        }
    }

    public struct DraftEdge: Sendable, Equatable, Hashable {
        public var from: String
        public var to: String
        public var kind: EdgeKind
        public var weight: Double

        public init(from: String, to: String, kind: EdgeKind = .prerequisite,
                    weight: Double = 1.0) {
            self.from = from; self.to = to; self.kind = kind; self.weight = weight
        }
    }

    /// Something changed on the way in. Every one of these is shown to the user — a graph
    /// that quietly repaired itself is a graph nobody can debug when it comes out wrong.
    public enum Repair: Sendable, Equatable {
        case droppedDuplicateConcept(name: String, mergedInto: String)
        case droppedExistingConcept(name: String)
        case droppedUnresolvableEdge(from: String, to: String)
        case droppedSelfEdge(name: String)
        case droppedDuplicateEdge(from: String, to: String)
        case brokeCycle(from: String, to: String)
        case droppedUnnamedConcept

        public var describedForUser: String {
            switch self {
            case .droppedDuplicateConcept(let name, let target):
                "Merged “\(name)” into “\(target)” — same concept, different wording."
            case .droppedExistingConcept(let name):
                "Skipped “\(name)” — you already have it in this skill."
            case .droppedUnresolvableEdge(let from, let to):
                "Dropped a link from “\(from)” to “\(to)” — one of them isn't in the graph."
            case .droppedSelfEdge(let name):
                "Dropped a link from “\(name)” to itself."
            case .droppedDuplicateEdge(let from, let to):
                "Dropped a repeated link from “\(from)” to “\(to)”."
            case .brokeCycle(let from, let to):
                "Broke a circular dependency by removing “\(from)” → “\(to)”. "
                + "Check that ordering — it was the weakest link in the loop."
            case .droppedUnnamedConcept:
                "Dropped a concept with no name."
            }
        }
    }

    public var concepts: [DraftConcept]
    public var edges: [DraftEdge]
    public var repairs: [Repair]

    public init(concepts: [DraftConcept], edges: [DraftEdge], repairs: [Repair] = []) {
        self.concepts = concepts
        self.edges = edges
        self.repairs = repairs
    }

    public var isEmpty: Bool { concepts.isEmpty }

    /// Placeholder identity for the throwaway `ConceptGraph` built during validation.
    ///
    /// `LearningCore` must stay deterministic, so `UUID()` is banned here — and it would be
    /// pointless anyway: these concepts exist only long enough to run cycle detection and
    /// topological sort, both of which key on `id`. Real UUIDs are assigned by `Persistence`
    /// when the draft is accepted.
    public static let scratchUUID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    /// Prerequisite edges only, as a display order.
    public func topologicalNames() -> [String] {
        let ids = Dictionary(uniqueKeysWithValues: concepts.enumerated().map { ($1.name, Int64($0)) })
        let graph = resolvedGraph(ids: ids)
        guard let order = try? graph.topologicalOrder() else { return concepts.map(\.name) }
        let names = Dictionary(uniqueKeysWithValues: ids.map { ($1, $0) })
        return order.compactMap { names[$0] }
    }

    private func resolvedGraph(ids: [String: Int64]) -> ConceptGraph {
        ConceptGraph(
            concepts: concepts.compactMap { draft in
                ids[draft.name].map {
                    Concept(id: $0, uuid: Self.scratchUUID, skillID: 0, name: draft.name,
                            summary: draft.summary, difficulty: draft.difficulty,
                            estimatedMinutes: draft.estimatedMinutes)
                }
            },
            edges: edges.compactMap { edge in
                guard let from = ids[edge.from], let to = ids[edge.to] else { return nil }
                return ConceptEdge(fromID: from, toID: to, kind: edge.kind, weight: edge.weight)
            })
    }
}

/// Turns raw model output into a draft that can safely become rows.
///
/// Deterministic and pure: the same model output always yields the same draft, which is what
/// makes a bad generation reproducible from the recorded response instead of a story about
/// what happened once.
public struct ConceptGraphNormalizer: Sendable {

    /// Above this similarity, two names are treated as the same concept.
    ///
    /// Deliberately high. Merging two genuinely distinct concepts is far worse than leaving
    /// a near-duplicate: the user can merge by hand in one gesture (`FR-KNW-06`), but a
    /// concept silently folded into another is invisible and takes its prerequisites with
    /// it. "Binary search" and "binary search trees" must survive as two.
    public var similarityThreshold: Double
    public var maximumConcepts: Int

    public init(similarityThreshold: Double = 0.92, maximumConcepts: Int = 80) {
        self.similarityThreshold = similarityThreshold
        self.maximumConcepts = maximumConcepts
    }

    /// Normalises, de-duplicates, resolves edges, and breaks cycles.
    ///
    /// - Parameter existing: names already in the skill. Regeneration must not propose
    ///   concepts the user already has, and must never touch their edits (`FR-KNW-07`).
    public func normalize(concepts rawConcepts: [ConceptGraphDraft.DraftConcept],
                          edges rawEdges: [ConceptGraphDraft.DraftEdge],
                          existing: [String] = []) -> ConceptGraphDraft {
        var repairs: [ConceptGraphDraft.Repair] = []
        var kept: [ConceptGraphDraft.DraftConcept] = []
        /// Every name seen so far → the canonical name it maps to. Also carries the
        /// original spellings, so edges written against a dropped duplicate still resolve.
        var canonical: [String: String] = [:]

        let existingKeys = Dictionary(
            existing.map { (Self.key($0), $0) }, uniquingKeysWith: { first, _ in first })

        for raw in rawConcepts {
            var concept = raw
            concept.name = raw.name.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            concept.summary = concept.summary?.trimmingCharacters(in: .whitespacesAndNewlines)
            concept.estimatedMinutes = min(max(concept.estimatedMinutes, 5), 240)

            guard !concept.name.isEmpty else {
                repairs.append(.droppedUnnamedConcept)
                continue
            }

            let key = Self.key(concept.name)

            if let already = existingKeys[key] {
                canonical[key] = already
                repairs.append(.droppedExistingConcept(name: concept.name))
                continue
            }
            if let match = kept.first(where: {
                Self.key($0.name) == key
                    || Self.similarity(Self.key($0.name), key) >= similarityThreshold
            }) {
                canonical[key] = match.name
                repairs.append(.droppedDuplicateConcept(name: concept.name,
                                                        mergedInto: match.name))
                continue
            }
            guard kept.count < maximumConcepts else {
                repairs.append(.droppedDuplicateConcept(name: concept.name,
                                                        mergedInto: "(over the size limit)"))
                continue
            }

            canonical[key] = concept.name
            kept.append(concept)
        }

        // ── Edges ───────────────────────────────────────────────────────────────────────
        var edges: [ConceptGraphDraft.DraftEdge] = []
        var seen: Set<String> = []
        let live = Set(kept.map { Self.key($0.name) })

        for raw in rawEdges {
            let fromKey = Self.key(raw.from)
            let toKey = Self.key(raw.to)

            guard let from = canonical[fromKey], let to = canonical[toKey],
                  live.contains(Self.key(from)), live.contains(Self.key(to)) else {
                repairs.append(.droppedUnresolvableEdge(from: raw.from, to: raw.to))
                continue
            }
            guard from != to else {
                repairs.append(.droppedSelfEdge(name: from))
                continue
            }
            let signature = "\(from)\u{1}\(to)\u{1}\(raw.kind.rawValue)"
            guard seen.insert(signature).inserted else {
                repairs.append(.droppedDuplicateEdge(from: from, to: to))
                continue
            }

            var edge = raw
            edge.from = from
            edge.to = to
            edge.weight = min(max(raw.weight, 0.1), 1.0)
            edges.append(edge)
        }

        // ── Cycles ──────────────────────────────────────────────────────────────────────
        // A generated graph regularly contains a loop or two. Break the weakest link and
        // say so, rather than rejecting the whole generation (`FR-KNW-05`).
        let ids = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1.name, Int64($0)) })
        let names = Dictionary(uniqueKeysWithValues: ids.map { ($1, $0) })
        let graph = ConceptGraph(
            concepts: kept.compactMap { draft in
                ids[draft.name].map {
                    Concept(id: $0, uuid: ConceptGraphDraft.scratchUUID, skillID: 0, name: draft.name)
                }
            },
            edges: edges.compactMap { edge in
                guard let from = ids[edge.from], let to = ids[edge.to] else { return nil }
                return ConceptEdge(fromID: from, toID: to, kind: edge.kind, weight: edge.weight)
            })

        for cyclic in graph.cyclicEdges() {
            guard let from = names[cyclic.fromID], let to = names[cyclic.toID] else { continue }
            edges.removeAll { $0.from == from && $0.to == to && $0.kind == cyclic.kind }
            repairs.append(.brokeCycle(from: from, to: to))
        }

        return ConceptGraphDraft(concepts: kept, edges: edges, repairs: repairs)
    }

    // MARK: - Name matching

    /// Comparison key: case-folded, punctuation-stripped, whitespace-collapsed.
    ///
    /// Public because matching a model's spelling of a concept against the stored one is
    /// the same problem everywhere it comes up, and two implementations of it would drift.
    public static func key(_ name: String) -> String {
        name.lowercased()
            .replacingOccurrences(of: #"[^a-z0-9 ]"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// 1 − normalised Levenshtein distance.
    ///
    /// Public alongside `key` for the same reason: matching a model's spelling of a concept
    /// against a known one is one problem, and the eval harness has to do it too.
    public static func similarity(_ lhs: String, _ rhs: String) -> Double {
        if lhs == rhs { return 1 }
        if lhs.isEmpty || rhs.isEmpty { return 0 }

        let left = Array(lhs), right = Array(rhs)
        var previous = Array(0...right.count)
        var current = [Int](repeating: 0, count: right.count + 1)

        for i in 1...left.count {
            current[0] = i
            for j in 1...right.count {
                let cost = left[i - 1] == right[j - 1] ? 0 : 1
                current[j] = min(current[j - 1] + 1, previous[j] + 1, previous[j - 1] + cost)
            }
            swap(&previous, &current)
        }
        return 1 - Double(previous[right.count]) / Double(max(left.count, right.count))
    }
}
