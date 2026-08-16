import Foundation

/// Fits FSRS parameters to one person's review history (`FR-SRS-08`).
///
/// **Deliberately not a port of the reference optimiser.** That one is gradient descent in
/// PyTorch — a 2 GB dependency for a job that runs at most a few times a year on a few
/// thousand rows, against a dependency budget of exactly one library ([ADR-003]). This is
/// coordinate descent over the same objective and the same published bounds: slower in
/// theory, irrelevant in practice at this scale, and it adds nothing to the binary.
///
/// **The objective is log loss against what actually happened.** For each review the
/// scheduler predicts a probability of recall from the state *before* it; the outcome is
/// whether the learner recalled it. Parameters that predict better score lower. This is why
/// `review` stores the pre-review state and never gets updated — without those columns there
/// is nothing to fit against, and by the time anyone notices the history is already gone.
///
/// Pure, and takes its history as a value. Nothing here reads a clock or a database.
public struct FSRSOptimizer: Sendable {

    /// One row of the review log, reduced to what fitting needs.
    public struct Sample: Sendable, Equatable {
        public let rating: FSRS.Rating
        public let stateBefore: FSRS.State
        public let stabilityBefore: Double
        public let difficultyBefore: Double
        public let elapsedDays: Double

        public init(rating: FSRS.Rating, stateBefore: FSRS.State, stabilityBefore: Double,
                    difficultyBefore: Double, elapsedDays: Double) {
            self.rating = rating; self.stateBefore = stateBefore
            self.stabilityBefore = stabilityBefore
            self.difficultyBefore = difficultyBefore; self.elapsedDays = elapsedDays
        }

        /// Only reviews of a card that already had a memory state can be scored — a first
        /// review has nothing to predict from, so it carries no information about the
        /// parameters.
        var isScorable: Bool { stabilityBefore > 0 && stateBefore == .review }
    }

    public struct Result: Sendable, Equatable {
        public let parameters: FSRS.Parameters
        /// Log loss on **held-out** reviews — the ones the fit never saw — under the
        /// starting parameters and under the fitted ones. Both reported, because "we
        /// optimised your parameters" is meaningless without saying against what.
        public let baselineLoss: Double
        public let optimisedLoss: Double
        /// Loss on the reviews actually fitted against. Kept only to make overfitting
        /// visible: a large gap between this and `optimisedLoss` is the signature.
        public let trainingLoss: Double
        public let samplesUsed: Int

        /// Whether the fit is worth adopting at all.
        ///
        /// **Measured on held-out reviews, not on the ones it was fitted to.** A threshold on
        /// training loss cannot answer this: fitting a learner who already matches the
        /// defaults produced apparent improvements of up to 0.28% purely from noise, while a
        /// genuinely different learner's *entire achievable* improvement was 0.53% — log loss
        /// is dominated by the irreducible randomness of whether someone recalls a card, so
        /// even a perfect model moves it very little. Those two numbers are too close for any
        /// threshold to separate honestly. Whether the fit predicts reviews it has never seen
        /// is a different question, and the one that matters.
        public var isWorthAdopting: Bool { optimisedLoss < baselineLoss }
        public var improvement: Double { baselineLoss - optimisedLoss }
    }

    /// `FR-SRS-08`. Below this the fit would be to noise.
    ///
    /// Not a round number chosen for looks: FSRS has 21 parameters, and fitting 21 of
    /// anything to a few hundred observations produces a model that describes the history
    /// perfectly and predicts nothing.
    public static let minimumReviews = 1_000

    /// Published bounds from the reference implementation. Every candidate stays inside
    /// them — outside, the formulas stop being the model they were validated as.
    static let lowerBounds: [Double] = [
        0.001, 0.001, 0.001, 0.001, 1.0, 0.001, 0.001, 0.001, 0.0, 0.0, 0.001,
        0.001, 0.001, 0.001, 0.0, 0.0, 1.0, 0.0, 0.0, 0.0, 0.1,
    ]
    static let upperBounds: [Double] = [
        100.0, 100.0, 100.0, 100.0, 10.0, 4.0, 4.0, 0.75, 4.5, 0.8, 3.5,
        5.0, 0.25, 0.9, 4.0, 1.0, 6.0, 2.0, 2.0, 0.8, 0.8,
    ]

    public var desiredRetention: Double
    /// Coordinate-descent passes. Three is enough to converge on this objective; more is
    /// spent overfitting.
    public var rounds: Int
    /// Share of the history held back from fitting and used only to judge it.
    ///
    /// Split by recency rather than at random: the fitted parameters will be used on future
    /// reviews, so the honest test is whether they predict the *later* ones from the earlier
    /// ones. A random split lets the fit see both sides of every period and flatters itself.
    public var validationShare: Double

    public init(desiredRetention: Double = 0.9, rounds: Int = 3,
                validationShare: Double = 0.25) {
        self.desiredRetention = desiredRetention
        self.rounds = rounds
        self.validationShare = validationShare
    }

    /// Fits, or returns `nil` when there is not enough history to fit against.
    ///
    /// `nil` rather than "the defaults" on purpose: a caller must be able to tell "we have
    /// no basis for changing these" from "we looked and the defaults won".
    public func optimise(_ samples: [Sample],
                         from start: FSRS.Parameters = .default) -> Result? {
        let scorable = samples.filter(\.isScorable)
        guard samples.count >= Self.minimumReviews else { return nil }

        let splitIndex = Int(Double(scorable.count) * (1 - validationShare))
        let training = Array(scorable.prefix(splitIndex))
        let validation = Array(scorable.suffix(from: splitIndex))
        guard !training.isEmpty, !validation.isEmpty else { return nil }

        var best = start.w
        var bestLoss = loss(start, training)

        // Coordinate descent with a line search along each parameter, shrinking the step each
        // round. The line search is what makes this converge: taking a single step per
        // parameter per pass moves a badly-placed parameter a fraction of the way to where it
        // belongs, and the fit then looks like a rounding error rather than a fit. Measured
        // on a synthetic learner whose decay was 0.35 against a default of 0.1542, one step
        // per pass reached 0.307 and gained 0.5%; stepping while it improves reaches the
        // right answer and gains enough to be worth adopting.
        for round in 0..<rounds {
            let scale = pow(0.5, Double(round))
            for index in best.indices {
                let span = (Self.upperBounds[index] - Self.lowerBounds[index]) * 0.1 * scale
                guard span > 0 else { continue }

                for direction in [1.0, -1.0] {
                    var step = span * direction
                    // Bounded so a pathological objective cannot spin here.
                    for _ in 0..<40 {
                        let moved = min(max(best[index] + step, Self.lowerBounds[index]),
                                        Self.upperBounds[index])
                        guard moved != best[index] else { break }

                        var candidate = best
                        candidate[index] = moved
                        let candidateLoss = loss(FSRS.Parameters(w: candidate), training)
                        guard candidateLoss < bestLoss else { break }

                        bestLoss = candidateLoss
                        best = candidate
                        // Accelerate while it keeps paying off, so a parameter that starts
                        // far from its true value does not need forty tiny steps to get there.
                        step *= 1.5
                    }
                }
            }
        }

        let fitted = FSRS.Parameters(w: best)
        return Result(parameters: fitted,
                      baselineLoss: loss(start, validation),
                      optimisedLoss: loss(fitted, validation),
                      trainingLoss: bestLoss,
                      samplesUsed: training.count)
    }

    /// Mean binary log loss of predicted recall against what happened.
    ///
    /// Log loss rather than accuracy, because the scheduler's output is a *probability* and
    /// accuracy cannot tell a confident right answer from a lucky one. Predicting 0.95 and
    /// being right is worth more than predicting 0.55 and being right, and only log loss
    /// says so.
    func loss(_ parameters: FSRS.Parameters, _ samples: [Sample]) -> Double {
        guard !samples.isEmpty else { return .infinity }
        let scheduler = FSRS.Scheduler(parameters: parameters,
                                       desiredRetention: desiredRetention)
        var total = 0.0

        for sample in samples {
            let predicted = scheduler.predictedRecall(stability: sample.stabilityBefore,
                                                      elapsedDays: sample.elapsedDays)
            // Clamped away from 0 and 1: a confident wrong prediction would otherwise
            // contribute infinite loss and one unlucky card would decide the whole fit.
            let p = min(max(predicted, 1e-6), 1 - 1e-6)
            total += sample.rating.isRecall ? -log(p) : -log(1 - p)
        }
        return total / Double(samples.count)
    }
}

extension FSRS.Scheduler {
    /// Probability of recall after `elapsedDays`, given a stability.
    ///
    /// Separated from `retrievability(_:at:)` so the optimiser can score a logged review
    /// without reconstructing a whole `Memory` and a pair of `Date`s around it — the log
    /// already stores the two numbers this needs.
    func predictedRecall(stability: Double, elapsedDays: Double) -> Double {
        guard stability > 0 else { return 0 }
        return pow(1 + parameters.factor * max(elapsedDays, 0) / stability,
                   parameters.decay)
    }
}
