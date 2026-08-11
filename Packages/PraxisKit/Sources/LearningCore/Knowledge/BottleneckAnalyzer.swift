import Foundation

/// Finds the concept whose weakness is costing the most.
///
/// This is the single most valuable computation in the app and it is deliberately *not* an
/// AI call. "Shortest paths is gating 7 downstream concepts, ~2.5h to unblock" is arithmetic
/// over the graph; a model would only paraphrase it, and would occasionally paraphrase it
/// wrongly (ADR-015).
public struct BottleneckAnalyzer: Sendable {

    public struct Score: Identifiable, Hashable, Sendable {
        public let id: Int64
        /// How much downstream progress this concept is holding up.
        public let unlockValue: Double
        /// `unlockValue` per estimated hour of work. What the ranking sorts on.
        public let priority: Double
        public let mastery: Double
        public let estimatedHours: Double
        /// Directly-blocked concepts, for the explanation string.
        public let blockedCount: Int
        /// Every downstream concept, at any distance.
        public let downstreamCount: Int

        /// The sentence shown on the skill overview. Concrete, and checkable against the
        /// graph — principle 3.
        public func explanation(name: String) -> String {
            guard blockedCount > 0 else {
                return "\"\(name)\" is weak but isn't blocking anything else yet."
            }
            let hours = estimatedHours < 1
                ? "\(Int(estimatedHours * 60)) min"
                : String(format: "%.1fh", estimatedHours)
            return "\"\(name)\" is gating \(downstreamCount) downstream "
                 + "concept\(downstreamCount == 1 ? "" : "s"). Estimated \(hours) to unblock."
        }
    }

    /// Weight of a blocked concept by hop distance. Immediate dependents matter most;
    /// something six hops away is barely affected by today's decision.
    private let distanceFalloff: Double
    /// Ignore concepts already above this — they aren't bottlenecks, they're done.
    private let masteryCeiling: Double

    public init(distanceFalloff: Double = 1.0, masteryCeiling: Double = 70) {
        self.distanceFalloff = distanceFalloff
        self.masteryCeiling = masteryCeiling
    }

    public func rank(graph: ConceptGraph, masteries: [Int64: Mastery]) -> [Score] {
        // Only concepts you could actually start on. Something locked behind an unmet
        // prerequisite is not a bottleneck — it is a symptom of one, and ranking it would
        // send you at work you cannot do yet.
        let available = Set(graph.frontier(masteries: masteries))

        return graph.concepts.values
            .filter { available.contains($0.id) }
            .compactMap { concept -> Score? in
                let mastery = masteries[concept.id]?.score ?? 0
                guard mastery < masteryCeiling else { return nil }

                let downstream = graph.downstream(of: concept.id)
                guard !downstream.isEmpty || mastery < 40 else { return nil }

                // Each downstream concept contributes in proportion to how far from mastered
                // it is, discounted by distance. A downstream concept you've already learned
                // is not being blocked by anything.
                let unlockValue = downstream.reduce(0.0) { total, entry in
                    let theirMastery = (masteries[entry.id]?.score ?? 0) / 100
                    let weight = distanceFalloff / Double(entry.distance)
                    return total + weight * (1 - theirMastery)
                }

                let hours = max(Double(concept.estimatedMinutes) / 60, 0.25)
                let gap = 1 - mastery / 100

                // unlockValue × gap ÷ hours (docs/07 § 1.2). A concept that blocks nothing
                // scores zero here however weak it is — that is the definition of the
                // question being asked. "What am I worst at" is a different question, and
                // the mistake ledger answers it.
                let priority = unlockValue * gap / hours

                return Score(
                    id: concept.id,
                    unlockValue: unlockValue,
                    priority: priority,
                    mastery: mastery,
                    estimatedHours: hours,
                    blockedCount: downstream.filter { $0.distance == 1 }.count,
                    downstreamCount: downstream.count
                )
            }
            // Ties broken by id so the ranking is stable between launches.
            .sorted { ($0.priority, Double($1.id)) > ($1.priority, Double($0.id)) }
    }

    /// The single concept to surface on Today, if there is a clear one.
    ///
    /// Returns nil when nothing stands out — Today says "nothing obvious" rather than
    /// manufacturing a bottleneck, for the same reason the weekly review is allowed to say
    /// there's nothing to cut.
    public func primary(graph: ConceptGraph, masteries: [Int64: Mastery],
                        minimumLead: Double = 1.15) -> Score? {
        let ranked = rank(graph: graph, masteries: masteries)
        guard let first = ranked.first else { return nil }
        guard first.unlockValue > 0 else { return nil }
        guard ranked.count > 1 else { return first }

        // If the top two are within noise of each other, there is no single bottleneck.
        let second = ranked[1]
        guard second.priority <= 0 || first.priority / second.priority >= minimumLead else {
            return nil
        }
        return first
    }
}
