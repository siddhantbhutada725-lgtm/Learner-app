import Foundation
import LearningCore

/// Everything S03 and S04 need, derived once.
///
/// Nothing here is computed in a view `body` (`CLAUDE.md`): the graph, the grouping, the
/// bottleneck ranking and the locked/blocked state are all resolved up front so scrolling a
/// 300-concept skill stays at 120 fps.
///
/// Pure and `Sendable`, which is why it lives beside the views rather than inside them —
/// the whole screen's logic is testable without rendering anything.
public struct SkillOverviewModel: Sendable {
    public let skill: Skill
    public let graph: ConceptGraph
    public let masteries: [Int64: Mastery]
    public let rows: [Row]
    public let groups: [Group]
    public let bottleneck: BottleneckAnalyzer.Score?
    public let summary: Summary

    public struct Row: Identifiable, Sendable {
        public let id: Int64
        public let concept: Concept
        public let mastery: Mastery
        public let isLocked: Bool
        /// Names of the unmet prerequisites, for the lock tooltip.
        public let blockedBy: [String]
        public let unlocksCount: Int

        public var masteryScore: Double { mastery.score }
        /// Shown instead of a number when there isn't enough behind it (`docs/17 § W2`).
        public var showsRoughEstimate: Bool { !mastery.isReliable && mastery.score > 0 }
    }

    public struct Group: Identifiable, Sendable {
        public let id: Int
        public let title: String
        public let rows: [Row]
        public var averageMastery: Double {
            guard !rows.isEmpty else { return 0 }
            return rows.reduce(0) { $0 + $1.masteryScore } / Double(rows.count)
        }
    }

    public struct Summary: Sendable {
        public let conceptCount: Int
        public let masteredCount: Int
        public let averageMastery: Double
        public let hasAnyEvidence: Bool

        /// Concepts at or above this count as mastered on the overview.
        public static let masteredThreshold: Double = 70
    }

    public init(skill: Skill, graph: ConceptGraph, masteries: [Int64: Mastery],
                analyzer: BottleneckAnalyzer = BottleneckAnalyzer()) {
        self.skill = skill
        self.graph = graph
        self.masteries = masteries

        let depths = graph.depths()
        let rows = graph.concepts.values
            .sorted { ($0.depth, $0.name) < ($1.depth, $1.name) }
            .map { concept -> Row in
                let mastery = masteries[concept.id] ?? .unknown
                let blockers = graph.blockers(for: concept.id, masteries: masteries)
                return Row(
                    id: concept.id,
                    concept: concept,
                    mastery: mastery,
                    isLocked: !blockers.isEmpty,
                    blockedBy: blockers.compactMap { graph[$0]?.name }.sorted(),
                    unlocksCount: graph.downstream(of: concept.id).count
                )
            }
        self.rows = rows

        // Grouped by topological depth: "what can I start now" reads directly off the top
        // group, which is the question the screen exists to answer.
        self.groups = Dictionary(grouping: rows) { depths[$0.id] ?? $0.concept.depth }
            .sorted { $0.key < $1.key }
            .map { depth, rows in
                Group(id: depth,
                      title: depth == 0 ? "Foundations" : "Layer \(depth + 1)",
                      rows: rows.sorted { $0.concept.name < $1.concept.name })
            }

        self.bottleneck = analyzer.primary(graph: graph, masteries: masteries)

        let scores = rows.map(\.masteryScore)
        self.summary = Summary(
            conceptCount: rows.count,
            masteredCount: scores.filter { $0 >= Summary.masteredThreshold }.count,
            averageMastery: scores.isEmpty ? 0 : scores.reduce(0, +) / Double(scores.count),
            hasAnyEvidence: masteries.values.contains { $0.hasAbilityData }
        )
    }

    public func row(for conceptID: Int64) -> Row? {
        rows.first { $0.id == conceptID }
    }

    /// The sentence under the bottleneck card, or nil when there is no clear one.
    public var bottleneckExplanation: String? {
        guard let bottleneck, let concept = graph[bottleneck.id] else { return nil }
        return bottleneck.explanation(name: concept.name)
    }

    /// Weakest first, mastered excluded — the "worth attention" list.
    public func weakest(limit: Int = 3) -> [Row] {
        rows.filter { $0.masteryScore < Summary.masteredThreshold && !$0.isLocked }
            .sorted { $0.masteryScore < $1.masteryScore }
            .prefix(limit)
            .map { $0 }
    }

    public func strongest(limit: Int = 3) -> [Row] {
        rows.filter { $0.mastery.hasAbilityData }
            .sorted { $0.masteryScore > $1.masteryScore }
            .prefix(limit)
            .map { $0 }
    }
}

/// Backing model for S04.
public struct ConceptDetailModel: Sendable {
    public let concept: Concept
    public let mastery: Mastery
    public let components: [Mastery.Component]
    public let prerequisites: [Concept]
    public let unlocks: [Concept]
    public let blockedBy: [Concept]
    public let isLocked: Bool

    public init(conceptID: Int64, graph: ConceptGraph, masteries: [Int64: Mastery],
                cardCount: Int = 0, subtopicsProbed: Int = 0, subtopicsTotal: Int = 0,
                daysSincePractice: Double? = nil) throws {
        guard let concept = graph[conceptID] else { throw Failure.notFound }
        self.concept = concept

        let mastery = masteries[conceptID] ?? .unknown
        self.mastery = mastery
        self.components = mastery.components(cardCount: cardCount,
                                             subtopicsProbed: subtopicsProbed,
                                             subtopicsTotal: subtopicsTotal,
                                             daysSincePractice: daysSincePractice)

        self.prerequisites = graph.prerequisites(of: conceptID).compactMap { graph[$0] }
        self.unlocks = graph.downstream(of: conceptID, maxDepth: 1).compactMap { graph[$0.id] }
        let blockers = graph.blockers(for: conceptID, masteries: masteries)
        self.blockedBy = blockers.compactMap { graph[$0] }
        self.isLocked = !blockers.isEmpty
    }

    public enum Failure: Error { case notFound }

    /// The caveat shown above the number when the evidence is thin. Returning nil means the
    /// score can be presented plainly.
    public var caveat: String? {
        if mastery.isPropagated {
            return "Inferred from prerequisites — this concept hasn't been tested yet."
        }
        if mastery.evidenceCount == 0 {
            return "Nothing measured yet."
        }
        if !mastery.isReliable {
            return "Only \(mastery.evidenceCount) attempts — treat this as a rough estimate."
        }
        return nil
    }
}
