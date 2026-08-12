import Foundation

/// Where the diagnostic thinks the learner sits, concept by concept.
///
/// The type exists to keep one distinction impossible to lose on the way to the screen:
/// **tested and inferred are different claims**, and `docs/05 § S05` requires them shown
/// apart. A flat `[Int64: Double]` would let a later refactor quietly merge them.
public struct Placement: Sendable, Equatable {
    public struct Entry: Sendable, Equatable, Identifiable {
        public let conceptID: Int64
        public var id: Int64 { conceptID }
        public var mastery: Mastery
        public var band: Band
        /// Probes asked about this concept. Zero for everything inferred.
        public var probeCount: Int
        /// One line the UI can show verbatim. Written here rather than in the view because
        /// the reasoning is a property of the estimate, not of its presentation.
        public var reasoning: String

        public var wasTested: Bool { probeCount > 0 }
    }

    /// How a concept is reported. The wireframe's three columns, plus the honest fourth
    /// case for concepts nothing could be said about at all.
    public enum Band: String, CaseIterable, Sendable, Comparable {
        /// Comfortably above the concept's own difficulty.
        case known
        /// Around even odds — the interesting band, and where a plan should start.
        case shaky
        /// Below the concept's difficulty, but with some evidence behind the claim.
        case notMet
        /// No evidence at all: never probed, and no probed prerequisite to infer from.
        case unknown

        private var order: Int { Self.allCases.firstIndex(of: self)! }
        public static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }
    }

    /// Overall ability across the skill.
    public var theta: Double
    public var thetaSE: Double
    public var probeCount: Int
    public var duration: TimeInterval
    public var termination: DiagnosticEngine.Termination
    public var entries: [Entry]
    /// The concept to start on — the shallowest thing that is both unlocked and not yet
    /// known.
    public var startingPointConceptID: Int64?

    /// True when the run stopped before it was precise enough. The placement is still
    /// worth showing; it just has to say so (`UF-03`).
    public var isProvisional: Bool {
        termination != .precisionReached
    }

    public func entry(_ conceptID: Int64) -> Entry? {
        entries.first { $0.conceptID == conceptID }
    }

    public var tested: [Entry] { entries.filter(\.wasTested) }
    public var inferred: [Entry] { entries.filter { !$0.wasTested && $0.band != .unknown } }

    public func entries(in band: Band) -> [Entry] {
        entries.filter { $0.band == band }
    }

    /// Coarse label for the headline. Bands are the Elo quartiles the difficulty seeds
    /// already imply, so "intermediate" means the same thing here as `.medium` does there.
    public var levelLabel: String {
        switch theta {
        case ..<1050: "beginner"
        case ..<1350: "intermediate"
        case ..<1650: "advanced"
        default: "expert"
        }
    }
}

/// Turns a finished diagnostic run into a `Placement`.
///
/// Pure and synchronous, like everything else here — which means the question "would this
/// run have placed me correctly?" is answerable from a fixture rather than by sitting
/// through twelve minutes of questions.
public struct PlacementCalculator: Sendable {

    /// Probability of success at the concept's own difficulty, above which the concept is
    /// reported as known.
    public var knownThreshold: Double
    /// Below this, reported as not met.
    public var shakyThreshold: Double
    /// SD of the per-concept prior around the global estimate — how far a couple of probes
    /// are allowed to move one concept away from the overall placement.
    ///
    /// 200 puts a single wrong answer about 170 points below the overall estimate: enough
    /// to show up as the weak spot it is, not enough to strand the concept somewhere the
    /// learner can see is wrong.
    public var conceptPriorSD: Double
    public var attenuation: Double

    public init(knownThreshold: Double = 0.75, shakyThreshold: Double = 0.40,
                conceptPriorSD: Double = 200, attenuation: Double = 0.7) {
        self.knownThreshold = knownThreshold
        self.shakyThreshold = shakyThreshold
        self.conceptPriorSD = conceptPriorSD
        self.attenuation = attenuation
    }

    public func placement(state: DiagnosticEngine.State,
                          termination: DiagnosticEngine.Termination,
                          graph: ConceptGraph,
                          endedAt: Date) -> Placement {
        let measured = measuredByConcept(state: state)

        let propagated = MasteryCalculator()
            .propagateRecordingProvenance(measured: measured, graph: graph,
                                          attenuation: attenuation)
        let provenance = Dictionary(propagated.inferences.map { ($0.conceptID, $0) },
                                    uniquingKeysWith: { first, _ in first })
        let counts = state.probeCountsByConcept

        var entries: [Placement.Entry] = []
        for id in graph.concepts.keys.sorted() {
            let concept = graph.concepts[id]!
            let probes = counts[id] ?? 0

            guard let mastery = propagated.masteries[id] else {
                entries.append(.init(conceptID: id, mastery: .unknown, band: .unknown,
                                     probeCount: 0,
                                     reasoning: "never tested, and nothing it depends on was either"))
                continue
            }

            let band = self.band(theta: mastery.theta, concept: concept)
            entries.append(.init(
                conceptID: id, mastery: mastery, band: band, probeCount: probes,
                reasoning: probes > 0
                    ? testedReasoning(state: state, conceptID: id, probes: probes,
                                      mastery: mastery)
                    : inferredReasoning(provenance[id], graph: graph, mastery: mastery)))
        }

        return Placement(
            theta: state.theta,
            thetaSE: state.thetaSE,
            probeCount: state.probeCount,
            duration: state.elapsed(at: endedAt),
            termination: termination,
            entries: entries,
            startingPointConceptID: startingPoint(entries: entries, graph: graph))
    }

    // MARK: - Per-concept estimates

    /// Per-concept θ, shrunk toward the overall estimate.
    ///
    /// Two probes about hash tables is not enough to claim a hash-table-specific ability, so
    /// each concept starts at the global θ and is pulled toward its own evidence in
    /// proportion to how much of it there is. Without this, a single unlucky answer produces
    /// a confident-looking concept estimate 300 points below everything around it, and the
    /// placement screen shows a bar the learner knows is wrong — which is exactly how a
    /// diagnostic loses its authority.
    private func measuredByConcept(state: DiagnosticEngine.State) -> [Int64: Mastery] {
        let priorInformation = 1 / (conceptPriorSD * conceptPriorSD)
        var grouped: [Int64: [DiagnosticResponse]] = [:]
        for response in state.responses { grouped[response.conceptID, default: []].append(response) }

        return grouped.mapValues { responses in
            var information = priorInformation
            var gradient = 0.0

            for response in responses {
                let p = DiagnosticEngine.probability(theta: state.theta,
                                                     difficulty: response.difficulty,
                                                     guessing: response.guessing)
                information += DiagnosticEngine.information(theta: state.theta,
                                                            difficulty: response.difficulty,
                                                            guessing: response.guessing)
                gradient += DiagnosticEngine.scale * (response.outcome.score - p)
            }

            let theta = min(max(state.theta + gradient / information, 600), 2000)
            return Mastery(
                theta: theta,
                // Never narrower than the overall estimate it was derived from.
                thetaSE: max(1 / sqrt(information), state.thetaSE),
                retention: 0,
                coverage: 0,
                recency: 0,
                evidenceCount: responses.count,
                isPropagated: false
            )
        }
    }

    private func band(theta: Double, concept: Concept) -> Placement.Band {
        let p = DiagnosticEngine.probability(theta: theta,
                                             difficulty: concept.difficulty.eloSeed)
        if p >= knownThreshold { return .known }
        if p >= shakyThreshold { return .shaky }
        return .notMet
    }

    // MARK: - Reasoning

    private func testedReasoning(state: DiagnosticEngine.State, conceptID: Int64,
                                 probes: Int, mastery: Mastery) -> String {
        let responses = state.responses.filter { $0.conceptID == conceptID }
        let correct = responses.filter { $0.outcome == .correct }.count
        let dontKnow = responses.filter { $0.outcome == .dontKnow }.count

        var text = "\(correct)/\(probes) correct"
        if dontKnow > 0 {
            // Worth calling out separately: it is the difference between a gap and an error.
            text += ", \(dontKnow) answered “I don’t know”"
        }
        return text + " · θ \(Int(mastery.theta.rounded())) ±\(Int(mastery.thetaSE.rounded()))"
    }

    private func inferredReasoning(_ inference: MasteryCalculator.Inference?, graph: ConceptGraph,
                                   mastery: Mastery) -> String {
        guard let inference, let source = graph.concepts[inference.boundedBy] else {
            return "inferred from prerequisites, not tested"
        }
        let hedge = inference.isSecondHand ? ", which was itself inferred" : ""
        return "not tested — inferred from “\(source.name)”\(hedge)"
    }

    // MARK: - Starting point

    /// The shallowest unlocked concept that isn't already known.
    ///
    /// Deliberately not "the weakest concept": the weakest thing is usually weak *because*
    /// its prerequisites are, and sending someone straight at it is how a plan fails in
    /// week one.
    ///
    /// Unlocking is decided on **bands, not `Mastery.score`**. Right after a diagnostic the
    /// only component with any data is ability, so a concept the placement is about to call
    /// "you clearly know this" can still score 35/100 and fail the score threshold in
    /// `ConceptGraph.isUnlocked` — leaving the screen recommending an unrelated island
    /// concept while claiming the real prerequisite was already mastered. The band asks the
    /// question that actually matters here: are you above *this concept's own* difficulty.
    private func startingPoint(entries: [Placement.Entry], graph: ConceptGraph) -> Int64? {
        let byID = Dictionary(entries.map { ($0.conceptID, $0) }, uniquingKeysWith: { a, _ in a })
        let depths = graph.depths()

        func isSatisfied(_ id: Int64) -> Bool {
            if graph.concepts[id]?.userState == .known { return true }
            return byID[id]?.band == .known
        }

        let candidates = graph.concepts.values
            .filter(\.isSchedulable)
            .map(\.id)
            .filter { byID[$0]?.band != .known }

        return candidates.min { lhs, rhs in
            let left = byID[lhs], right = byID[rhs]
            // Prefer something reachable, then something actually measured — a starting
            // point justified by a guess is a worse first impression than one justified by
            // an answer.
            let leftKey = (graph.prerequisites(of: lhs).allSatisfy(isSatisfied) ? 0 : 1,
                           left?.wasTested == true ? 0 : 1,
                           depths[lhs] ?? 0, left?.mastery.theta ?? 0, lhs)
            let rightKey = (graph.prerequisites(of: rhs).allSatisfy(isSatisfied) ? 0 : 1,
                            right?.wasTested == true ? 0 : 1,
                            depths[rhs] ?? 0, right?.mastery.theta ?? 0, rhs)
            return leftKey < rightKey
        }
    }
}
