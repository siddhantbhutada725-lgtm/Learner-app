import Foundation

/// FSRS-6 — the scheduler that decides when a card comes back (`FR-SRS-01`, [ADR-011]).
///
/// A **port, not a reimplementation.** Every formula here is transcribed from the reference
/// implementation (`open-spaced-repetition/py-fsrs`, `fsrs/scheduler.py`) and pinned by its
/// published test vectors in `FSRSReferenceVectorTests`. That is the whole reason ADR-011
/// chose FSRS over inventing something: the vectors turn a research problem into a port with
/// a pass/fail gate. **If you change a number in here, a reference vector must fail** — if it
/// doesn't, the change is untested rather than safe.
///
/// Pure and time-injected like everything else in `LearningCore`: `review(_:rating:at:)`
/// takes the review instant rather than reading a clock, which is what makes "what does the
/// queue look like in 90 days" a test instead of a wait.
public enum FSRS {

    /// The 21 model weights. Index-addressed rather than named because the reference
    /// implementation, the optimiser, and every published parameter set are all expressed
    /// as a flat array — naming them here would mean translating at every boundary and
    /// getting it wrong once.
    public struct Parameters: Sendable, Equatable {
        public var w: [Double]

        /// FSRS-6 defaults, as shipped by the reference implementation.
        public static let `default` = Parameters(w: [
            0.212, 1.2931, 2.3065, 8.2956, 6.4133, 0.8334, 3.0194, 0.001,
            1.8722, 0.1666, 0.796, 1.4835, 0.0614, 0.2629, 1.6483, 0.6014,
            1.8729, 0.5425, 0.0912, 0.0658, 0.1542,
        ])

        public init(w: [Double]) { self.w = w }

        public var isValid: Bool { w.count == 21 }

        /// The forgetting curve's exponent. Negative — retrievability decays.
        var decay: Double { -w[20] }
        /// Chosen so that `R = 0.9` exactly when elapsed time equals stability.
        var factor: Double { pow(0.9, 1 / decay) - 1 }
    }

    public enum Rating: Int, Sendable, Equatable, CaseIterable, Codable {
        case again = 1, hard = 2, good = 3, easy = 4

        /// Whether this counts as a successful recall. `hard` does — it was remembered,
        /// just not comfortably, and treating it as a lapse is the most common way people
        /// misread FSRS.
        public var isRecall: Bool { self != .again }
    }

    /// Matches `card.fsrs_state` in the schema (`docs/04 §4.6`).
    ///
    /// `new` is this app's name for what the reference calls a `Learning` card that has
    /// never been reviewed — there, "no memory state yet" is represented by nil stability.
    /// Both encodings pass the same branch; ours just survives a round-trip through SQLite.
    public enum State: Int, Sendable, Equatable, Codable {
        case new = 0, learning = 1, review = 2, relearning = 3
    }

    /// What the scheduler needs to know about a card, and nothing else.
    ///
    /// Deliberately not the `Card` domain type: the scheduler must be testable against the
    /// reference vectors without a database row, a concept, or a front and back.
    public struct Memory: Sendable, Equatable {
        public var state: State
        /// Which learning/relearning step the card is on. `nil` in the `review` state.
        public var step: Int?
        /// Days until retrievability falls to 90%. `nil` before the first review.
        public var stability: Double?
        /// 1–10. How hard this card is for this learner.
        public var difficulty: Double?
        public var due: Date?
        public var lastReview: Date?
        public var reps: Int
        public var lapses: Int

        public init(state: State = .new, step: Int? = 0, stability: Double? = nil,
                    difficulty: Double? = nil, due: Date? = nil, lastReview: Date? = nil,
                    reps: Int = 0, lapses: Int = 0) {
            self.state = state; self.step = step
            self.stability = stability; self.difficulty = difficulty
            self.due = due; self.lastReview = lastReview
            self.reps = reps; self.lapses = lapses
        }
    }

    /// The result of a review: the card's new memory state, plus everything `FR-SRS-07`
    /// requires be logged immutably.
    ///
    /// The `before` fields travel with the result rather than being read back off the card,
    /// because by the time a caller writes the row the card has already moved on — and a
    /// review log with post-review state in the "before" columns is a log that can never
    /// reconstruct anything, which is the one job it has.
    public struct Review: Sendable, Equatable {
        public var memory: Memory
        /// What the learner answered. Part of the result rather than something the caller
        /// remembers, because it is a column of the immutable log and reconstructing the
        /// history without it is impossible — every other field is a consequence of it.
        public var rating: Rating
        public var stateBefore: State
        public var stabilityBefore: Double
        public var difficultyBefore: Double
        public var elapsedDays: Double
        public var scheduledDays: Int
        /// Predicted probability of recall at the moment of review. `nil` for a first review,
        /// where there is no memory state to predict from.
        public var retrievability: Double?
    }

    // MARK: - The scheduler

    public struct Scheduler: Sendable {
        public var parameters: Parameters
        /// The probability of recall the intervals aim at. Lower means longer intervals and
        /// more forgetting; higher means shorter intervals and more reviews.
        public var desiredRetention: Double
        /// Sub-day steps a new card walks through before it enters the review schedule.
        public var learningSteps: [TimeInterval]
        /// Steps a lapsed card walks through before returning to review.
        public var relearningSteps: [TimeInterval]
        public var maximumInterval: Int

        public init(parameters: Parameters = .default,
                    desiredRetention: Double = 0.9,
                    learningSteps: [TimeInterval] = [60, 600],
                    relearningSteps: [TimeInterval] = [600],
                    maximumInterval: Int = 36_500) {
            self.parameters = parameters
            self.desiredRetention = desiredRetention
            self.learningSteps = learningSteps
            self.relearningSteps = relearningSteps
            self.maximumInterval = maximumInterval
        }

        private var w: [Double] { parameters.w }
        private var decay: Double { parameters.decay }
        private var factor: Double { parameters.factor }

        // MARK: Retrievability

        /// Probability the learner still recalls this card at `date` (`docs/04 §9`).
        ///
        /// This is what FSRS buys over SM-2 and why `concept_mastery.retention_est` can
        /// exist at all: an explicit memory model answers "how likely am I to remember this
        /// right now", which an interval-only scheduler cannot.
        public func retrievability(_ memory: Memory, at date: Date) -> Double {
            guard let stability = memory.stability, let lastReview = memory.lastReview,
                  stability > 0 else { return 0 }
            let elapsed = Double(max(0, Self.wholeDays(from: lastReview, to: date)))
            return pow(1 + factor * elapsed / stability, decay)
        }

        // MARK: The review

        /// Applies a rating and returns the card's new state.
        ///
        /// The shape follows the reference exactly — a switch over the current state, each
        /// arm updating memory and then choosing an interval. It is longer than it would be
        /// if the arms were merged, and it stays this way on purpose: the vectors pin the
        /// behaviour arm by arm, and the arms genuinely differ in ways that are easy to
        /// smear together when refactoring for elegance.
        public func review(_ card: Memory, rating: Rating, at now: Date) -> Review {
            var memory = card
            let elapsedWholeDays = memory.lastReview.map {
                Self.wholeDays(from: $0, to: now)
            }
            let elapsedDays = memory.lastReview.map {
                now.timeIntervalSince($0) / 86_400
            } ?? 0

            let stateBefore = memory.state
            let stabilityBefore = memory.stability ?? 0
            let difficultyBefore = memory.difficulty ?? 0
            let predictedR = memory.stability == nil ? nil : retrievability(memory, at: now)

            let interval: TimeInterval

            switch memory.state {
            case .new, .learning:
                updateMemory(&memory, rating: rating, elapsedWholeDays: elapsedWholeDays,
                             at: now)
                interval = stepInterval(&memory, rating: rating, steps: learningSteps,
                                        relapseTo: .learning)

            case .review:
                // A lapse from `review` is what `lapses` counts. Learning-state failures
                // are not lapses — nothing had been learned yet to lapse from.
                if rating == .again { memory.lapses += 1 }
                updateMemory(&memory, rating: rating, elapsedWholeDays: elapsedWholeDays,
                             at: now)

                if rating == .again, !relearningSteps.isEmpty {
                    memory.state = .relearning
                    memory.step = 0
                    interval = relearningSteps[0]
                } else {
                    memory.state = .review
                    memory.step = nil
                    interval = Double(nextInterval(stability: memory.stability ?? 0)) * 86_400
                }

            case .relearning:
                updateMemory(&memory, rating: rating, elapsedWholeDays: elapsedWholeDays,
                             at: now)
                interval = stepInterval(&memory, rating: rating, steps: relearningSteps,
                                        relapseTo: .relearning)
            }

            memory.reps += 1
            memory.lastReview = now
            memory.due = now.addingTimeInterval(interval)

            return Review(
                memory: memory,
                rating: rating,
                stateBefore: stateBefore,
                stabilityBefore: stabilityBefore,
                difficultyBefore: difficultyBefore,
                elapsedDays: elapsedDays,
                // What the log records is the whole-day interval the card was actually
                // given, which is what a later optimiser needs — not the sub-day step.
                scheduledDays: Int((interval / 86_400).rounded(.down)),
                retrievability: predictedR)
        }

        /// Stability and difficulty, before any interval is chosen.
        ///
        /// Three cases, and the middle one is the one people drop: a card reviewed twice in
        /// the same day must use the short-term formula, not the long-term one, or every
        /// re-study within a session inflates stability as though a day had passed.
        private func updateMemory(_ memory: inout Memory, rating: Rating,
                                  elapsedWholeDays: Int?, at now: Date) {
            if memory.stability == nil || memory.difficulty == nil {
                memory.stability = clampStability(w[rating.rawValue - 1])
                memory.difficulty = clampDifficulty(initialDifficulty(rating: rating))
            } else if let elapsed = elapsedWholeDays, elapsed < 1 {
                memory.stability = shortTermStability(stability: memory.stability!,
                                                      rating: rating)
                memory.difficulty = nextDifficulty(difficulty: memory.difficulty!,
                                                   rating: rating)
            } else {
                memory.stability = nextStability(
                    difficulty: memory.difficulty!, stability: memory.stability!,
                    retrievability: retrievability(memory, at: now), rating: rating)
                memory.difficulty = nextDifficulty(difficulty: memory.difficulty!,
                                                   rating: rating)
            }
        }

        /// Walks the learning or relearning ladder and returns the next interval.
        ///
        /// Shared between the two ladders because they differ only in which array they walk
        /// and which state a failure returns to — the reference has this logic twice, and
        /// the duplication is a known source of drift between implementations.
        private func stepInterval(_ memory: inout Memory, rating: Rating,
                                  steps: [TimeInterval], relapseTo: State) -> TimeInterval {
            let step = memory.step ?? 0

            // Graduation, including the edge case where the card was scheduled under a
            // scheduler with more steps than this one now has.
            if steps.isEmpty || (step >= steps.count && rating.isRecall) {
                memory.state = .review
                memory.step = nil
                return Double(nextInterval(stability: memory.stability ?? 0)) * 86_400
            }

            switch rating {
            case .again:
                memory.state = relapseTo
                memory.step = 0
                return steps[0]

            case .hard:
                memory.state = relapseTo
                memory.step = step
                if step == 0 && steps.count == 1 { return steps[0] * 1.5 }
                if step == 0 && steps.count >= 2 { return (steps[0] + steps[1]) / 2 }
                return steps[step]

            case .good:
                if step + 1 == steps.count {
                    memory.state = .review
                    memory.step = nil
                    return Double(nextInterval(stability: memory.stability ?? 0)) * 86_400
                }
                memory.state = relapseTo
                memory.step = step + 1
                return steps[step + 1]

            case .easy:
                memory.state = .review
                memory.step = nil
                return Double(nextInterval(stability: memory.stability ?? 0)) * 86_400
            }
        }

        // MARK: The formulas

        func initialDifficulty(rating: Rating) -> Double {
            w[4] - pow(M_E, w[5] * Double(rating.rawValue - 1)) + 1
        }

        /// Days until retrievability decays to `desiredRetention`.
        func nextInterval(stability: Double) -> Int {
            let days = (stability / factor) * (pow(desiredRetention, 1 / decay) - 1)
            // Banker's rounding, matching the reference implementation's `round()`. Swift's
            // default `.rounded()` rounds halves away from zero and disagrees on exact .5 —
            // which is rare, silent, and off by a whole day when it happens.
            let rounded = Int(days.rounded(.toNearestOrEven))
            return min(max(rounded, 1), maximumInterval)
        }

        /// Stability change for a review inside the same day.
        func shortTermStability(stability: Double, rating: Rating) -> Double {
            var increase = pow(M_E, w[17] * (Double(rating.rawValue) - 3 + w[18]))
                         * pow(stability, -w[19])
            // A successful same-day review may never *reduce* stability.
            if rating.isRecall { increase = max(increase, 1.0) }
            return clampStability(stability * increase)
        }

        /// Difficulty after a rating, damped and reverted toward the `easy` anchor.
        ///
        /// The mean reversion is what stops a card that was hard once from staying hard
        /// forever, and the linear damping makes the same rating move an already-hard card
        /// less than an easy one.
        func nextDifficulty(difficulty: Double, rating: Rating) -> Double {
            let delta = -(w[6] * Double(rating.rawValue - 3))
            let damped = difficulty + (10.0 - difficulty) * delta / 9.0
            let anchor = initialDifficulty(rating: .easy)
            return clampDifficulty(w[7] * anchor + (1 - w[7]) * damped)
        }

        func nextStability(difficulty: Double, stability: Double, retrievability: Double,
                           rating: Rating) -> Double {
            let next = rating == .again
                ? forgetStability(difficulty: difficulty, stability: stability,
                                  retrievability: retrievability)
                : recallStability(difficulty: difficulty, stability: stability,
                                  retrievability: retrievability, rating: rating)
            return clampStability(next)
        }

        func forgetStability(difficulty: Double, stability: Double,
                             retrievability: Double) -> Double {
            let longTerm = w[11] * pow(difficulty, -w[12])
                         * (pow(stability + 1, w[13]) - 1)
                         * pow(M_E, (1 - retrievability) * w[14])
            let shortTerm = stability / pow(M_E, w[17] * w[18])
            return min(longTerm, shortTerm)
        }

        func recallStability(difficulty: Double, stability: Double,
                             retrievability: Double, rating: Rating) -> Double {
            let hardPenalty = rating == .hard ? w[15] : 1
            let easyBonus = rating == .easy ? w[16] : 1
            return stability * (1 + pow(M_E, w[8])
                * (11 - difficulty)
                * pow(stability, -w[9])
                * (pow(M_E, (1 - retrievability) * w[10]) - 1)
                * hardPenalty * easyBonus)
        }

        // MARK: Bounds

        static let minimumStability = 0.001
        static let minimumDifficulty = 1.0
        static let maximumDifficulty = 10.0

        func clampStability(_ value: Double) -> Double { max(value, Self.minimumStability) }
        func clampDifficulty(_ value: Double) -> Double {
            min(max(value, Self.minimumDifficulty), Self.maximumDifficulty)
        }

        /// Whole days between two instants, floored.
        ///
        /// Floored rather than rounded, and it matters: the reference uses Python's
        /// `timedelta.days`, so a review 23 hours later is *zero* days elapsed and takes the
        /// same-day branch. Rounding here would send it down the long-term branch and every
        /// vector involving a same-day review would drift.
        static func wholeDays(from start: Date, to end: Date) -> Int {
            Int((end.timeIntervalSince(start) / 86_400).rounded(.down))
        }
    }
}
