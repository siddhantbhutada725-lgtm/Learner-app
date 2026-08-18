import Foundation

/// Classifies a mistake from behavioural signals alone, with no model.
///
/// This is the `computeLocally` rung for `classify_mistake` (`docs/08 § 5`), and it exists
/// because that capability is **measured as inadequate at the local tier** — `qwen3:8b`
/// scores 30% against the 0.80 bar (`docs/17 § R7`). A fallback that is only reached when
/// the network is down would be decoration; this one is reached routinely.
///
/// **It answers `nil` far more often than it answers a category, and that is the design.**
/// Latency and confidence can tell you a slip from a retrieval failure, because those leave
/// marks in *how* someone answered. They cannot tell you `conceptual` from `procedural` from
/// `misread` — those differ only in what the answer *says*, and nothing here reads it. A
/// heuristic that guessed between them would be labelling three-sevenths of the taxonomy at
/// chance and filing the result as evidence, which is worse than declining: patterns cluster
/// on category, so a wrong category does not merely fail to help, it manufactures a pattern
/// that is not there.
public struct MistakeHeuristic: Sendable {

    /// What can be observed without reading the answer.
    public struct Signals: Sendable, Equatable {
        public var latencySeconds: Double
        /// The learner's own median for this kind of item. Comparing against a global
        /// constant would classify a slow, careful person as confused every time.
        public var medianSeconds: Double
        /// 1–5, as `attempt.confidence_post`. `nil` when they were not asked.
        public var confidence: Int?
        /// Whether the answer was left empty or visibly abandoned.
        public var wasAbandoned: Bool
        /// Whether this concept has been answered correctly before. Distinguishes a
        /// retrieval failure from never having known it.
        public var hasPriorSuccess: Bool
        /// Whether the material has been practised at all. This is the whole difference
        /// between `careless` and `overconfidence`: the same fast, certain, wrong answer
        /// means a slip on established ground and a bad guess on new ground.
        public var isEstablished: Bool

        public init(latencySeconds: Double, medianSeconds: Double, confidence: Int? = nil,
                    wasAbandoned: Bool = false, hasPriorSuccess: Bool = false,
                    isEstablished: Bool = false) {
            self.latencySeconds = latencySeconds
            self.medianSeconds = medianSeconds
            self.confidence = confidence
            self.wasAbandoned = wasAbandoned
            self.hasPriorSuccess = hasPriorSuccess
            self.isEstablished = isEstablished
        }

        /// Guarded against a zero or missing median, which would otherwise make every ratio
        /// infinite and every mistake `time_management` on a learner's first session.
        public var latencyRatio: Double? {
            guard medianSeconds > 0 else { return nil }
            return latencySeconds / medianSeconds
        }
    }

    /// Below this multiple of their median, an answer was not deliberated.
    public var fastRatio: Double
    /// Above this, they laboured over it.
    public var slowRatio: Double
    /// Above this, the time itself is the finding.
    public var stalledRatio: Double
    public var confidentAtLeast: Int
    public var unsureAtMost: Int

    public init(fastRatio: Double = 0.4, slowRatio: Double = 2.0, stalledRatio: Double = 2.5,
                confidentAtLeast: Int = 4, unsureAtMost: Int = 2) {
        self.fastRatio = fastRatio
        self.slowRatio = slowRatio
        self.stalledRatio = stalledRatio
        self.confidentAtLeast = confidentAtLeast
        self.unsureAtMost = unsureAtMost
    }

    /// The category the signals support, or `nil` when they support none.
    ///
    /// Order matters and is not arbitrary. Abandonment is checked first because it is the
    /// one signal that is a fact rather than an inference — the answer is not there. After
    /// that, fast-and-certain and slow-and-unsure are read, and everything else declines.
    public func classify(_ signals: Signals) -> MistakeCategory? {
        if signals.wasAbandoned { return .timeManagement }

        guard let ratio = signals.latencyRatio else { return nil }
        let confidence = signals.confidence

        if ratio <= fastRatio, let confidence, confidence >= confidentAtLeast {
            // The same observation, two readings, separated by whether there was anything
            // to slip on.
            return signals.isEstablished ? .careless : .overconfidence
        }

        // **Recall is checked before stalling, and the order is load-bearing.** A retrieval
        // failure is slow by nature, so the two rules overlap on every case where someone
        // laboured over something they used to know — and testing stalling first labelled
        // all of them `time_management`. Being slow is not the same as running out of time;
        // having known it before is what separates them.
        let unsure = confidence.map { $0 <= unsureAtMost } ?? false
        if ratio >= slowRatio, signals.hasPriorSuccess, unsure {
            return .recall
        }

        // Laboured, unsure, and never knew it: the time spent is the finding. Not claimed
        // when they knew it before — that is the recall case above.
        if ratio >= stalledRatio, !signals.hasPriorSuccess,
           confidence.map({ $0 <= unsureAtMost }) ?? true {
            return .timeManagement
        }

        // `conceptual`, `procedural` and `misread` differ only in what was written. Nothing
        // here has read it, so nothing here may claim them.
        return nil
    }
}
