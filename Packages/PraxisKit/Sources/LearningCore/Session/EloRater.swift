import Foundation

/// Updates the learner's ability and the item's difficulty from one graded attempt.
///
/// Two ratings move in opposite directions from the same surprise: getting a hard item right
/// raises you and lowers it. The learner side uses Fisher scoring — the same update the
/// diagnostic uses (`DiagnosticEngine.apply`) — so a session continues the estimate the
/// placement started rather than restarting it on a different scale. The item side uses
/// plain Elo with a decaying K, because an item's difficulty is a population statistic and
/// there is no prior worth defending.
public struct EloRater: Sendable {

    public struct Outcome: Sendable, Equatable {
        public let learnerTheta: Double
        public let learnerSE: Double
        public let itemRating: Double
        /// What the model expected before seeing the answer. Kept because it is the honest
        /// way to describe an attempt afterwards — "you got a 78%-likely item wrong" is
        /// information; "you got it wrong" is not.
        public let expected: Double
        /// Fisher information this attempt contributed. The caller accumulates it.
        public let information: Double

        /// True when the result was a genuine surprise in either direction. Drives the
        /// "that one was harder than it looked" note in the recap.
        public var wasSurprising: Bool {
            abs(expected - 0.5) > 0.30
        }
    }

    /// K for a brand-new item, and the floor it decays to.
    ///
    /// Item ratings must move fast at first — a generated item arrives with a guessed
    /// difficulty and nothing behind it — and then settle, or a well-calibrated item would
    /// be knocked around by every subsequent attempt.
    public var maxItemK: Double
    public var minItemK: Double
    /// Attempts at which K has fallen halfway to its floor.
    public var itemKHalfLife: Double
    /// Cap on how far one attempt may move θ. One answer should never visibly throw the
    /// estimate, especially early when the standard error is wide.
    public var maxThetaStep: Double

    public init(maxItemK: Double = 40, minItemK: Double = 8,
                itemKHalfLife: Double = 20, maxThetaStep: Double = 120) {
        self.maxItemK = maxItemK
        self.minItemK = minItemK
        self.itemKHalfLife = itemKHalfLife
        self.maxThetaStep = maxThetaStep
    }

    /// - Parameter score: 1.0 correct, 0.0 incorrect, or partial credit from a rubric.
    ///   **Hint discounting is the caller's job** — `score * pow(0.6, hints)` — because only
    ///   the session knows how many hints were actually taken, and applying it twice would
    ///   silently halve a learner's credit.
    public func update(theta: Double, thetaSE: Double,
                       itemRating: Double, itemN: Int,
                       score: Double) -> Outcome {
        let clampedScore = min(max(score, 0), 1)
        let expected = AbilityScale.probability(theta: theta, difficulty: itemRating)
        let information = AbilityScale.information(theta: theta, difficulty: itemRating)

        // ── Learner: Fisher scoring against the prior-inclusive information total ────────
        // The step shrinks automatically as evidence accumulates, so there is no K schedule
        // to tune on this side and no way for a long session to run the estimate away.
        let priorInformation = 1 / max(thetaSE * thetaSE, 1e-9)
        let totalInformation = priorInformation + information
        let gradient = AbilityScale.scale * (clampedScore - expected)
        let rawStep = totalInformation > 0 ? gradient / totalInformation : 0
        let step = min(max(rawStep, -maxThetaStep), maxThetaStep)

        // ── Item: plain Elo, moving opposite, with K decaying as the rating settles ──────
        let k = minItemK + (maxItemK - minItemK) / (1 + Double(itemN) / itemKHalfLife)
        let newRating = itemRating + k * (expected - clampedScore)

        return Outcome(
            learnerTheta: AbilityScale.clampTheta(theta + step),
            // Never widens: a graded attempt is evidence, even when it is a surprise.
            learnerSE: min(1 / sqrt(totalInformation), thetaSE),
            itemRating: AbilityScale.clampTheta(newRating),
            expected: expected,
            information: information)
    }

    public func expectedScore(theta: Double, itemRating: Double) -> Double {
        AbilityScale.probability(theta: theta, difficulty: itemRating)
    }

    /// The item rating that yields the target success probability for this learner.
    ///
    /// 0.85 is the desirable-difficulty band the whole session engine aims at — high enough
    /// that practice stays productive, low enough that it is still practice
    /// (`docs/17 § W5` records why the single number is a simplification).
    public func targetRating(theta: Double, targetSuccess: Double = 0.85) -> Double {
        AbilityScale.difficulty(theta: theta, forSuccess: targetSuccess)
    }
}
