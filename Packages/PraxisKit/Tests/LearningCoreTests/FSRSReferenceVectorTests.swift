import Testing
import Foundation
@testable import LearningCore

/// `FR-SRS-02`: the scheduler reproduces the published FSRS reference vectors.
///
/// Every expectation in this file is transcribed from the reference implementation's own
/// test suite (`open-spaced-repetition/py-fsrs`, `tests/test_basic.py`, FSRS-6) — the
/// numbers are **not** recorded from this implementation's output. That distinction is the
/// entire value of the suite: a self-consistency test passes just as happily when the port
/// is wrong in a way that is stable, which is exactly how a scheduling bug survives to
/// production and then quietly costs a year of retention.
///
/// Fuzzing is off throughout. The reference vectors are generated with `enable_fuzzing=False`
/// for the same reason we do not ship fuzz through this path: a test whose expected values
/// depend on a random draw tests nothing.
@Suite("FSRS reference vectors")
struct FSRSReferenceVectorTests {

    private let scheduler = FSRS.Scheduler()
    private let epoch = Date(timeIntervalSince1970: 1_669_725_000)   // 2022-11-29 12:30 UTC

    /// `test_review_card`: thirteen ratings, and the interval each one produces.
    ///
    /// The canonical vector. It walks new → learning → review, lapses twice into relearning,
    /// and climbs back out — so a single failure here localises to a state transition rather
    /// than to "FSRS is wrong somewhere".
    @Test("The canonical interval sequence")
    func canonicalIntervals() {
        let ratings: [FSRS.Rating] = [.good, .good, .good, .good, .good, .good,
                                      .again, .again,
                                      .good, .good, .good, .good, .good]
        let expected = [0, 2, 11, 46, 163, 498, 0, 0, 2, 4, 7, 12, 21]

        var memory = FSRS.Memory()
        var reviewedAt = epoch
        var intervals: [Int] = []

        for rating in ratings {
            let result = scheduler.review(memory, rating: rating, at: reviewedAt)
            memory = result.memory
            // The reference measures `(card.due - card.last_review).days`, which floors —
            // so every sub-day learning step reads as 0.
            intervals.append(FSRS.Scheduler.wholeDays(from: memory.lastReview!,
                                                      to: memory.due!))
            reviewedAt = memory.due!
        }

        #expect(intervals == expected)
    }

    /// `test_memo_state`: stability and difficulty after a specific six-review history.
    ///
    /// The intervals above would still pass if stability were off by a constant that the
    /// rounding to whole days hid. This pins the underlying state to four decimal places,
    /// which nothing can hide inside.
    @Test("Stability and difficulty after a known history")
    func memoryState() {
        let ratings: [FSRS.Rating] = [.again, .good, .good, .good, .good, .good]
        let gaps = [0, 0, 1, 3, 8, 21]

        var memory = FSRS.Memory()
        var reviewedAt = epoch

        for (rating, gap) in zip(ratings, gaps) {
            reviewedAt = reviewedAt.addingTimeInterval(Double(gap) * 86_400)
            memory = scheduler.review(memory, rating: rating, at: reviewedAt).memory
        }

        #expect(abs(memory.stability! - 53.62691) < 1e-4,
                "stability was \(memory.stability!)")
        #expect(abs(memory.difficulty! - 6.3574867) < 1e-4,
                "difficulty was \(memory.difficulty!)")
    }

    /// `test_repeated_correct_reviews`: difficulty saturates at the floor, not past it.
    @Test("Ten easy reviews drive difficulty to its floor")
    func difficultyFloor() {
        var memory = FSRS.Memory()
        for index in 0..<10 {
            memory = scheduler.review(memory, rating: .easy,
                                      at: epoch.addingTimeInterval(Double(index))).memory
        }
        #expect(memory.difficulty == 1.0)
    }

    /// `test_retrievability`: bounded in [0,1] at every state, and exactly 0 before the
    /// first review — there is no memory to predict from.
    @Test("Retrievability stays in range through every state")
    func retrievabilityRange() {
        var memory = FSRS.Memory()
        #expect(scheduler.retrievability(memory, at: epoch) == 0)

        for (rating, expectedState) in [(FSRS.Rating.good, FSRS.State.learning),
                                        (.good, .review),
                                        (.again, .relearning)] {
            memory = scheduler.review(memory, rating: rating, at: epoch).memory
            #expect(memory.state == expectedState)
            let r = scheduler.retrievability(memory, at: memory.due!)
            #expect(r >= 0 && r <= 1, "retrievability \(r) out of range in \(memory.state)")
        }
    }

    /// `test_good_learning_steps`: the default ladder is 1 minute, then 10, then graduate.
    @Test("Good walks the learning ladder and graduates")
    func goodLearningSteps() {
        var memory = FSRS.Memory()
        #expect(memory.state == .new)

        var result = scheduler.review(memory, rating: .good, at: epoch)
        memory = result.memory
        #expect(memory.state == .learning)
        #expect(memory.step == 1)
        #expect(abs(memory.due!.timeIntervalSince(epoch) - 600) < 1)

        result = scheduler.review(memory, rating: .good, at: memory.due!)
        let graduatedAt = memory.due!
        memory = result.memory
        #expect(memory.state == .review)
        #expect(memory.step == nil)
        #expect(memory.due!.timeIntervalSince(graduatedAt) >= 86_400)
    }

    /// `test_again_learning_steps`: a failure resets to the first step, not past it.
    @Test("Again resets to the first learning step")
    func againLearningSteps() {
        let result = scheduler.review(FSRS.Memory(), rating: .again, at: epoch)
        #expect(result.memory.state == .learning)
        #expect(result.memory.step == 0)
        #expect(abs(result.memory.due!.timeIntervalSince(epoch) - 60) < 1)
    }

    /// `test_hard_learning_steps`: hard on the first step is the mean of the first two —
    /// not a repeat of the first, and not a graduation.
    @Test("Hard on the first step averages the first two")
    func hardLearningSteps() {
        let result = scheduler.review(FSRS.Memory(), rating: .hard, at: epoch)
        #expect(result.memory.state == .learning)
        #expect(result.memory.step == 0)
        #expect(abs(result.memory.due!.timeIntervalSince(epoch) - (60 + 600) / 2) < 1)
    }

    /// `test_easy_learning_steps`: easy skips the ladder entirely.
    @Test("Easy graduates immediately")
    func easyLearningSteps() {
        let result = scheduler.review(FSRS.Memory(), rating: .easy, at: epoch)
        #expect(result.memory.state == .review)
        #expect(result.memory.step == nil)
        #expect(result.memory.due!.timeIntervalSince(epoch) >= 86_400)
    }

    /// `test_relearning`: a lapse from review enters relearning, and good returns it.
    @Test("A lapse enters relearning and good returns it to review")
    func relearning() {
        var memory = FSRS.Memory()
        var at = epoch
        for _ in 0..<2 {
            memory = scheduler.review(memory, rating: .good, at: at).memory
            at = memory.due!
        }
        #expect(memory.state == .review)

        memory = scheduler.review(memory, rating: .again, at: at).memory
        #expect(memory.state == .relearning)
        #expect(memory.step == 0)
        at = memory.due!

        memory = scheduler.review(memory, rating: .good, at: at).memory
        #expect(memory.state == .review)
        #expect(memory.step == nil)
    }

    /// `test_stability_lower_bound`: stability never falls to zero, however many failures.
    ///
    /// Zero stability would make the retrievability formula divide by zero and every
    /// subsequent interval undefined — the kind of bug that only appears for the one card
    /// the user has failed twenty times.
    @Test("Stability never reaches zero")
    func stabilityLowerBound() {
        var memory = FSRS.Memory()
        var at = epoch
        for _ in 0..<100 {
            memory = scheduler.review(memory, rating: .again, at: at).memory
            #expect(memory.stability! >= FSRS.Scheduler.minimumStability)
            at = memory.due!
        }
    }

    /// `test_same_day_hard_review_does_not_decrease_stability`.
    ///
    /// The same-day branch is the one most often dropped in a port, and dropping it is
    /// invisible until someone reviews a card twice in one session — which is precisely
    /// what a relearning step *is*.
    @Test("A same-day hard review never lowers stability")
    func sameDayHardHoldsStability() {
        var memory = FSRS.Memory()
        memory = scheduler.review(memory, rating: .easy, at: epoch).memory
        let before = memory.stability!

        memory = scheduler.review(memory, rating: .hard,
                                  at: epoch.addingTimeInterval(600)).memory
        #expect(memory.stability! >= before,
                "stability fell from \(before) to \(memory.stability!)")
    }

    /// Half-day intervals round to even, matching Python's `round()`.
    ///
    /// Added because mutation-testing this suite found the rounding mode was **not** pinned
    /// by any of the vectors above: swapping banker's rounding for Swift's default
    /// round-half-away-from-zero left all twelve of them green. The reference disagrees on
    /// exact halves, so the divergence is real, and it is worth a day of interval on the
    /// cards that hit it.
    ///
    /// At the default 0.9 retention the interval formula reduces to the stability itself —
    /// `(S / factor) * (0.9 ^ (1 / decay) - 1)` and `factor` is defined as exactly that
    /// second term — so an exact half is easy to construct.
    @Test("Exact half-day intervals round to even")
    func halfIntervalsRoundToEven() {
        #expect(scheduler.nextInterval(stability: 2.5) == 2)
        #expect(scheduler.nextInterval(stability: 3.5) == 4)
        #expect(scheduler.nextInterval(stability: 4.5) == 4)
        #expect(scheduler.nextInterval(stability: 5.5) == 6)
    }

    /// Lapses count only from the `review` state.
    ///
    /// Not a published vector — a rule of the reference implementation that this suite did
    /// not pin, and which then cost two rewrites of the leech tests one layer up. Failing a
    /// card that has never graduated is not a lapse: there is nothing to lapse *from*, and a
    /// learner still working through the learning steps has not forgotten anything yet.
    /// Counting those would make `FR-SRS-05` retire cards that were never learned.
    @Test("Only failures from the review state count as lapses")
    func lapsesCountFromReviewOnly() {
        var memory = FSRS.Memory()
        var at = epoch

        // Twenty failures from a standing start: still learning, still zero lapses.
        for _ in 0..<20 {
            memory = scheduler.review(memory, rating: .again, at: at).memory
            at = memory.due ?? at
        }
        #expect(memory.state == .learning)
        #expect(memory.lapses == 0, "a card that never graduated recorded \(memory.lapses) lapses")

        // Graduate it, then fail it — that one counts.
        memory = scheduler.review(memory, rating: .easy, at: at).memory
        at = memory.due ?? at
        #expect(memory.state == .review)

        memory = scheduler.review(memory, rating: .again, at: at).memory
        #expect(memory.state == .relearning)
        #expect(memory.lapses == 1)

        // And a failure from `relearning` is not a second lapse for the same forgetting.
        at = memory.due ?? at
        memory = scheduler.review(memory, rating: .again, at: at).memory
        #expect(memory.lapses == 1, "one forgetting was counted twice")
    }

    /// `test_maximum_interval`: the cap is obeyed however large stability grows.
    @Test("Intervals are capped at the configured maximum")
    func maximumInterval() {
        for cap in [1, 2, 7, 30, 365] {
            let capped = FSRS.Scheduler(maximumInterval: cap)
            var memory = FSRS.Memory()
            var at = epoch
            for _ in 0..<10 {
                memory = capped.review(memory, rating: .easy, at: at).memory
                let days = FSRS.Scheduler.wholeDays(from: memory.lastReview!,
                                                   to: memory.due!)
                #expect(days <= cap, "interval \(days) exceeded cap \(cap)")
                at = memory.due!
            }
        }
    }
}
