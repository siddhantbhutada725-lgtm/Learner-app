import Testing
import Foundation
@testable import LearningCore

/// `FR-SRS-08`. Fitting FSRS parameters to one person's review log.
///
/// The hard part of testing an optimiser is that "it produced some numbers" proves nothing.
/// So the history here is **generated from known parameters** that differ from the defaults:
/// a fit that works must move the loss toward those, and a fit that is broken cannot fake it.
@Suite("FSRS optimiser")
struct FSRSOptimizerTests {

    private let optimizer = FSRSOptimizer()

    /// Builds a synthetic review log from a learner whose memory follows `truth`.
    ///
    /// Deterministic — a seeded LCG, not `Double.random` — so a failure is reproducible and
    /// `LearningCore` stays free of ambient randomness.
    private func history(truth: FSRS.Parameters, count: Int,
                         seed: UInt64 = 42) -> [FSRSOptimizer.Sample] {
        var state = seed
        func next() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) / Double(UInt64(1) << 53)
        }

        let truthScheduler = FSRS.Scheduler(parameters: truth)
        var samples: [FSRSOptimizer.Sample] = []
        samples.reserveCapacity(count)

        for _ in 0..<count {
            // Drawn, not swept. A deterministic sweep over `index % 60` was the first
            // version, and it broke held-out validation: the optimiser splits by recency, so
            // a cycling fixture hands training and validation different slices of the
            // (stability, elapsed) space and every fit scores worse on data it has not seen
            // — including a fit that should have been perfect. A real review log is drawn
            // from one distribution throughout, and so is this now.
            let stability = 1 + next() * 59
            let elapsed = next() * 36
            let difficulty = 1 + next() * 9

            let p = truthScheduler.predictedRecall(stability: stability,
                                                   elapsedDays: elapsed)
            let recalled = next() < p
            samples.append(.init(rating: recalled ? .good : .again,
                                 stateBefore: .review,
                                 stabilityBefore: stability,
                                 difficultyBefore: difficulty,
                                 elapsedDays: elapsed))
        }
        return samples
    }

    // MARK: - The gate

    /// `FR-SRS-08`. 21 parameters fitted to a few hundred observations describes the history
    /// perfectly and predicts nothing.
    @Test("Below a thousand reviews it refuses to fit")
    func gateIsEnforced() {
        let samples = history(truth: .default, count: 999)
        #expect(optimizer.optimise(samples) == nil)
        #expect(FSRSOptimizer.minimumReviews == 1_000)
    }

    @Test("nil is returned for no history, not the defaults")
    func emptyHistoryRefuses() {
        #expect(optimizer.optimise([]) == nil)
    }

    /// A first review has no prior state to predict from, so it carries no information —
    /// a log made entirely of them must not be mistaken for a thousand usable observations.
    @Test("Reviews with no prior memory state are not fitted against")
    func firstReviewsAreNotScorable() {
        let samples = (0..<1_200).map { _ in
            FSRSOptimizer.Sample(rating: .good, stateBefore: .new, stabilityBefore: 0,
                                 difficultyBefore: 0, elapsedDays: 0)
        }
        #expect(optimizer.optimise(samples) == nil)
    }

    // MARK: - Fitting

    /// The assertion that actually tests the optimiser: a learner whose memory decays
    /// differently from the defaults should be fitted better than the defaults fit them.
    @Test("A learner unlike the defaults gets parameters that predict them better")
    func fitsAwayFromTheDefaults() throws {
        // A slower forgetting curve than the shipped default decay of 0.1542.
        var truth = FSRS.Parameters.default
        truth.w[20] = 0.35

        let samples = history(truth: truth, count: 3_000)
        let result = try #require(optimizer.optimise(samples))

        #expect(result.optimisedLoss < result.baselineLoss,
                "the fit did not predict held-out reviews better than the defaults")
        #expect(result.isWorthAdopting)
        // Fitted on 75%, judged on the 25% it never saw.
        #expect(result.samplesUsed == 2_250)

        // The strong claim: the fitted decay is nearer the truth than the default was.
        // "Loss went down" can be satisfied by luck; landing on the right parameter cannot.
        let fitted = result.parameters.w[20]
        let defaultDistance = abs(FSRS.Parameters.default.w[20] - truth.w[20])
        #expect(abs(fitted - truth.w[20]) < defaultDistance / 2,
                "decay fitted to \(fitted), truth is \(truth.w[20])")
    }

    /// The other half of honesty: when the learner *is* the default, whatever the fit found
    /// was noise, and it must not survive contact with reviews it has not seen.
    ///
    /// This is the case a threshold on training loss could not catch. Fitting a
    /// default-matching learner produced apparent improvements of up to 0.28% on the data it
    /// was fitted to, against a genuinely different learner's total achievable gain of 0.53%
    /// — too close to separate. Held-out loss separates them cleanly.
    @Test("A learner who matches the defaults gains nothing worth adopting")
    func defaultsAreNotBeaten() throws {
        let samples = history(truth: .default, count: 3_000, seed: 7)
        let result = try #require(optimizer.optimise(samples))

        #expect(!result.isWorthAdopting,
                "claimed a \(result.improvement) improvement fitting a learner who already matched the defaults")
    }

    @Test("Fitted parameters stay inside the published bounds")
    func boundsAreRespected() throws {
        var truth = FSRS.Parameters.default
        truth.w[20] = 0.5
        let result = try #require(optimizer.optimise(history(truth: truth, count: 2_000)))

        for (index, value) in result.parameters.w.enumerated() {
            #expect(value >= FSRSOptimizer.lowerBounds[index],
                    "w[\(index)] = \(value) is below its floor")
            #expect(value <= FSRSOptimizer.upperBounds[index],
                    "w[\(index)] = \(value) is above its ceiling")
        }
        #expect(result.parameters.isValid)
    }

    /// The fit has to produce a *usable* scheduler, not just a better number — parameters
    /// that score well and then throw on the first review would be worse than none.
    @Test("Fitted parameters still schedule")
    func fittedParametersSchedule() throws {
        var truth = FSRS.Parameters.default
        truth.w[20] = 0.4
        let result = try #require(optimizer.optimise(history(truth: truth, count: 2_000)))

        let scheduler = FSRS.Scheduler(parameters: result.parameters)
        var memory = FSRS.Memory()
        var at = Date(timeIntervalSince1970: 1_767_225_600)
        for rating in [FSRS.Rating.good, .good, .again, .good] {
            memory = scheduler.review(memory, rating: rating, at: at).memory
            at = memory.due ?? at
            #expect(memory.stability ?? 0 > 0)
            #expect((memory.difficulty ?? 0) >= 1)
        }
    }

    // MARK: - The objective

    @Test("Log loss punishes confident wrong predictions more than hedged ones")
    func lossShape() {
        let confidentAndWrong = [FSRSOptimizer.Sample(
            rating: .again, stateBefore: .review, stabilityBefore: 1000,
            difficultyBefore: 5, elapsedDays: 0)]
        let hedgedAndWrong = [FSRSOptimizer.Sample(
            rating: .again, stateBefore: .review, stabilityBefore: 1,
            difficultyBefore: 5, elapsedDays: 1)]

        #expect(optimizer.loss(.default, confidentAndWrong)
                > optimizer.loss(.default, hedgedAndWrong))
    }

    /// One unlucky card must not decide the whole fit.
    @Test("A certain prediction that fails is finite, not infinite")
    func lossIsClamped() {
        let impossible = [FSRSOptimizer.Sample(
            rating: .again, stateBefore: .review, stabilityBefore: 1e12,
            difficultyBefore: 5, elapsedDays: 0)]
        let value = optimizer.loss(.default, impossible)
        #expect(value.isFinite)
        #expect(value < 100)
    }
}
