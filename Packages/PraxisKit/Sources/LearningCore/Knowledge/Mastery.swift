import Foundation

/// How well a concept is known, decomposed.
///
/// The composite exists for sorting and for the progress bar. **The UI must never show it
/// alone** — the four components are always displayed alongside it (S04). A single opaque
/// 0–100 is exactly the kind of number that destroys trust the first time it disagrees with
/// the user's gut, and there is no way to argue with it.
public struct Mastery: Hashable, Sendable {
    /// Elo-scale ability, ~800–1800.
    public var theta: Double
    /// Standard error of `theta`. Displayed as a band, not hidden.
    public var thetaSE: Double
    /// Mean predicted recall across the concept's cards, 0–1. Zero when there are none.
    public var retention: Double
    /// Fraction of the concept's subtopics that have actually been probed, 0–1.
    public var coverage: Double
    /// Decay since last practice, 0–1.
    public var recency: Double
    /// Number of graded attempts behind `theta`.
    public var evidenceCount: Int
    /// True when this was inferred through the DAG rather than measured (`FR-DIA-05`).
    public var isPropagated: Bool

    /// Whether each component rests on any data at all.
    ///
    /// **"We have no retention data" is not "retention is zero."** Treating absence as zero
    /// makes a concept you have genuinely measured as strong score 31/100 purely because it
    /// has no flashcards yet — which then locks everything behind it and makes a fresh skill
    /// look unlearnable. Unavailable components are excluded and the remaining weights are
    /// renormalised.
    public var hasRetentionData: Bool
    public var hasCoverageData: Bool
    public var hasRecencyData: Bool

    public init(theta: Double = 1200, thetaSE: Double = 400, retention: Double = 0,
                coverage: Double = 0, recency: Double = 0, evidenceCount: Int = 0,
                isPropagated: Bool = false, hasRetentionData: Bool = false,
                hasCoverageData: Bool = false, hasRecencyData: Bool = false) {
        self.theta = theta; self.thetaSE = thetaSE; self.retention = retention
        self.coverage = coverage; self.recency = recency
        self.evidenceCount = evidenceCount; self.isPropagated = isPropagated
        self.hasRetentionData = hasRetentionData
        self.hasCoverageData = hasCoverageData
        self.hasRecencyData = hasRecencyData
    }

    public static let unknown = Mastery()

    /// Weights are judgement, not derivation — see `docs/17 § W3`. They are surfaced in the
    /// UI and configurable precisely because nobody should mistake them for physics.
    public enum Weight {
        public static let ability = 0.45
        public static let retention = 0.30
        public static let coverage = 0.15
        public static let recency = 0.10
    }

    /// θ mapped to 0–1 across the usable Elo range.
    public var normalisedAbility: Double {
        min(max((theta - 800) / 1000, 0), 1)
    }

    /// θ is a prior until something has actually been answered.
    public var hasAbilityData: Bool { evidenceCount > 0 || isPropagated }

    /// The composite, 0–100, over whichever components have data.
    ///
    /// With nothing measured this is 0 — not the 18 that θ's 1200 prior would otherwise
    /// contribute, which would have every untouched concept claiming partial mastery.
    public var score: Double {
        var weighted = 0.0
        var totalWeight = 0.0

        if hasAbilityData   { weighted += Weight.ability   * normalisedAbility; totalWeight += Weight.ability }
        if hasRetentionData { weighted += Weight.retention * retention;         totalWeight += Weight.retention }
        if hasCoverageData  { weighted += Weight.coverage  * coverage;          totalWeight += Weight.coverage }
        if hasRecencyData   { weighted += Weight.recency   * recency;           totalWeight += Weight.recency }

        guard totalWeight > 0 else { return 0 }
        return 100 * weighted / totalWeight
    }

    /// How much of the composite rests on real data, 0–1. Drives the "rough estimate"
    /// caveat in the UI: a score built from one component is not the same claim as a score
    /// built from four.
    public var evidenceBreadth: Double {
        var available = 0.0
        if hasAbilityData   { available += Weight.ability }
        if hasRetentionData { available += Weight.retention }
        if hasCoverageData  { available += Weight.coverage }
        if hasRecencyData   { available += Weight.recency }
        return available
    }

    /// Below this, the estimate is too noisy to present as fact. Elo at small n swings
    /// wildly (`docs/17 § W2`), so the UI shows "rough estimate" instead of a number.
    public static let reliabilityThreshold = 8
    public var isReliable: Bool { evidenceCount >= Self.reliabilityThreshold && !isPropagated }

    public struct Component: Hashable, Sendable, Identifiable {
        public let id: String
        public let label: String
        public let raw: Double
        /// Already renormalised, so contributions sum to `score`.
        public let weight: Double
        public let isAvailable: Bool
        public let detail: String
        public var contribution: Double { isAvailable ? raw * weight * 100 : 0 }
    }

    /// The decomposition the UI is required to show.
    ///
    /// Weights are renormalised over the available components so that the contributions
    /// shown add up to the composite displayed beside them. A decomposition that doesn't
    /// reconcile is worse than none.
    public func components(cardCount: Int, subtopicsProbed: Int, subtopicsTotal: Int,
                           daysSincePractice: Double?) -> [Component] {
        let total = evidenceBreadth
        func normalised(_ weight: Double) -> Double { total > 0 ? weight / total : 0 }

        return [
            Component(id: "ability", label: "Ability", raw: normalisedAbility,
                      weight: normalised(Weight.ability), isAvailable: hasAbilityData,
                      detail: !hasAbilityData
                          ? "no attempts yet"
                          : isPropagated
                              ? "inferred from prerequisites, not tested"
                              : "θ \(Int(theta)) ±\(Int(thetaSE)) from \(evidenceCount) attempts"),
            Component(id: "retention", label: "Retention", raw: retention,
                      weight: normalised(Weight.retention), isAvailable: hasRetentionData,
                      detail: cardCount == 0 ? "no cards yet" : "\(cardCount) cards"),
            Component(id: "coverage", label: "Coverage", raw: coverage,
                      weight: normalised(Weight.coverage), isAvailable: hasCoverageData,
                      detail: subtopicsTotal == 0
                          ? "not broken down yet"
                          : "\(subtopicsProbed) of \(subtopicsTotal) subtopics"),
            Component(id: "recency", label: "Recency", raw: recency,
                      weight: normalised(Weight.recency), isAvailable: hasRecencyData,
                      detail: daysSincePractice.map { "last seen \(Int($0))d ago" } ?? "never practised"),
        ]
    }
}

/// Computes `Mastery` from evidence. Pure, so "what does this look like in 90 days" is a
/// test rather than a guess.
public struct MasteryCalculator: Sendable {
    /// Recency half-life. At 45 days idle the recency term has fallen to ~0.37.
    public var recencyDecayDays: Double

    public init(recencyDecayDays: Double = 45) {
        self.recencyDecayDays = recencyDecayDays
    }

    public func compute(
        theta: Double,
        thetaSE: Double,
        evidenceCount: Int,
        retention: Double,
        cardCount: Int = 0,
        subtopicsProbed: Int,
        subtopicsTotal: Int,
        lastPractised: Date?,
        now: Date
    ) -> Mastery {
        let coverage = subtopicsTotal > 0
            ? min(Double(subtopicsProbed) / Double(subtopicsTotal), 1)
            : 0

        let recency: Double
        if let lastPractised {
            let days = max(now.timeIntervalSince(lastPractised) / 86_400, 0)
            recency = exp(-days / recencyDecayDays)
        } else {
            recency = 0
        }

        return Mastery(
            theta: theta, thetaSE: thetaSE,
            retention: min(max(retention, 0), 1),
            coverage: coverage, recency: recency,
            evidenceCount: evidenceCount, isPropagated: false,
            hasRetentionData: cardCount > 0,
            hasCoverageData: subtopicsTotal > 0,
            hasRecencyData: lastPractised != nil
        )
    }

    /// Estimates for concepts that were never directly probed, inferred through the DAG.
    ///
    /// The rule that matters: a propagated estimate is **never higher than the weakest
    /// measured prerequisite**. Getting this backwards would let the system conclude you're
    /// strong at Dijkstra because you're strong at arrays, which is exactly the kind of
    /// confident-and-wrong claim that costs trust permanently.
    ///
    /// Everything produced here is flagged `isPropagated` and rendered differently.
    public func propagate(
        measured: [Int64: Mastery],
        graph: ConceptGraph,
        attenuation: Double = 0.7
    ) -> [Int64: Mastery] {
        propagateRecordingProvenance(measured: measured, graph: graph,
                                     attenuation: attenuation).masteries
    }

    /// Where an inferred estimate came from.
    ///
    /// The placement screen has to say *why* it thinks you're weak at something it never
    /// tested (`docs/05 § S05`), and "because it depends on X, where you were slow but
    /// correct" is only sayable if the propagation remembers which prerequisite bound the
    /// estimate.
    public struct Inference: Hashable, Sendable {
        public let conceptID: Int64
        /// The weakest prerequisite — the one that actually bounded the estimate.
        public let boundedBy: Int64
        /// True when `boundedBy` was itself inferred, making this a second-hand guess.
        public let isSecondHand: Bool

        public init(conceptID: Int64, boundedBy: Int64, isSecondHand: Bool) {
            self.conceptID = conceptID
            self.boundedBy = boundedBy
            self.isSecondHand = isSecondHand
        }
    }

    /// `propagate`, plus the provenance of every inference it made.
    public func propagateRecordingProvenance(
        measured: [Int64: Mastery],
        graph: ConceptGraph,
        attenuation: Double = 0.7
    ) -> (masteries: [Int64: Mastery], inferences: [Inference]) {
        guard let order = try? graph.topologicalOrder() else { return (measured, []) }

        var result = measured
        var inferences: [Inference] = []

        for id in order {
            guard result[id] == nil else { continue }

            let prerequisites = graph.prerequisites(of: id)
            guard !prerequisites.isEmpty else { continue }

            let known = prerequisites.compactMap { prerequisite in
                result[prerequisite].map { (id: prerequisite, mastery: $0) }
            }
            guard !known.isEmpty else { continue }

            // The weakest link bounds the estimate, then attenuate for the extra hop. Ties
            // break on id to keep the reported provenance stable across runs.
            guard let weakest = known.min(by: {
                ($0.mastery.theta, $0.id) < ($1.mastery.theta, $1.id)
            }) else { continue }
            let inferred = 1200 + (weakest.mastery.theta - 1200) * attenuation

            result[id] = Mastery(
                theta: min(inferred, weakest.mastery.theta),
                // Wider than any measurement: this is a guess and must look like one.
                thetaSE: max(weakest.mastery.thetaSE * 1.5, 300),
                retention: 0, coverage: 0, recency: 0,
                evidenceCount: 0, isPropagated: true
            )
            inferences.append(Inference(conceptID: id, boundedBy: weakest.id,
                                        isSecondHand: weakest.mastery.isPropagated))
        }
        return (result, inferences)
    }
}
