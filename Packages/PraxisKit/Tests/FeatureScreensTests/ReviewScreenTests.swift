import Testing
import Foundation
import LearningCore
@testable import FeatureReview

/// S07's model. The two things worth pinning are the rating-button intervals and the backlog
/// sentence — the first is what makes honest self-rating possible, the second is what stops
/// people quitting after a week away.
@Suite("Review screen")
struct ReviewScreenTests {

    private let now = Date(timeIntervalSince1970: 1_767_225_600)

    // MARK: - Interval labels

    @Test("Sub-day intervals stay distinguishable")
    func subDayIntervals() {
        // Rounding these to days would render Again and Hard identically at the exact moment
        // the user is choosing between them.
        #expect(ReviewScreenModel.intervalLabel(seconds: 30) == "<1m")
        #expect(ReviewScreenModel.intervalLabel(seconds: 60) == "1m")
        #expect(ReviewScreenModel.intervalLabel(seconds: 600) == "10m")
        #expect(ReviewScreenModel.intervalLabel(seconds: 3_600) == "1h")
        #expect(ReviewScreenModel.intervalLabel(seconds: 6 * 3_600) == "6h")
    }

    @Test("Long intervals read in the largest sensible unit")
    func longIntervals() {
        #expect(ReviewScreenModel.intervalLabel(seconds: 86_400) == "1d")
        #expect(ReviewScreenModel.intervalLabel(seconds: 14 * 86_400) == "14d")
        #expect(ReviewScreenModel.intervalLabel(seconds: 60 * 86_400) == "2mo")
        #expect(ReviewScreenModel.intervalLabel(seconds: 400 * 86_400) == "1y")
    }

    // MARK: - Rating buttons

    /// The buttons must say what pressing them actually does, so they are built by asking the
    /// scheduler rather than by estimating.
    @Test("Every rating button carries the interval the scheduler would give it")
    func ratingsComeFromTheScheduler() {
        let scheduler = FSRS.Scheduler()
        var memory = FSRS.Memory()
        // Get the card into the review state, where the four ratings genuinely differ.
        for _ in 0..<3 {
            memory = scheduler.review(memory, rating: .good, at: now).memory
        }

        let choices = ReviewScreenModel.ratings(for: memory, scheduler: scheduler, now: now)
        #expect(choices.count == 4)
        #expect(choices.map(\.shortcut) == [1, 2, 3, 4])
        #expect(choices.map(\.label) == ["Again", "Hard", "Good", "Easy"])

        for choice in choices {
            let actual = scheduler.review(memory, rating: choice.rating, at: now)
            let seconds = (actual.memory.due ?? now).timeIntervalSince(now)
            #expect(choice.interval == ReviewScreenModel.intervalLabel(seconds: seconds),
                    "\(choice.label) promises \(choice.interval) but schedules something else")
        }
    }

    /// Non-decreasing, not strictly increasing.
    ///
    /// Written as strict first, and it failed: on a young card Hard and Good both land on
    /// day 2, because intervals round to whole days and the underlying stabilities are close
    /// enough to collapse. That is the reference implementation's behaviour, not a bug — so
    /// the test records the property FSRS actually guarantees rather than the one that felt
    /// tidier. The buttons still differ in what they do to stability, which shows up on the
    /// *next* review.
    @Test("Harder ratings never schedule further out than easier ones")
    func ratingsAreOrdered() {
        let scheduler = FSRS.Scheduler()
        var memory = FSRS.Memory()

        // Checked at three ages, because a young card collapses ratings that a mature one
        // separates — testing only one would miss whichever case broke.
        for round in 0..<3 {
            let due = FSRS.Rating.allCases.map { rating in
                scheduler.review(memory, rating: rating, at: now).memory.due ?? now
            }
            #expect(due[0] <= due[1], "round \(round): Again scheduled after Hard")
            #expect(due[1] <= due[2], "round \(round): Hard scheduled after Good")
            #expect(due[2] <= due[3], "round \(round): Good scheduled after Easy")
            #expect(due[0] < due[3], "round \(round): Again and Easy were indistinguishable")

            memory = scheduler.review(memory, rating: .good, at: now).memory
        }
    }

    /// On a mature card the four ratings must genuinely separate, or the buttons are
    /// decoration and self-rating carries no information.
    @Test("On a mature card every rating schedules a different day")
    func maturedRatingsSeparate() {
        let scheduler = FSRS.Scheduler()
        var memory = FSRS.Memory()
        var at = now
        for _ in 0..<6 {
            memory = scheduler.review(memory, rating: .good, at: at).memory
            at = memory.due ?? at
        }

        let due = FSRS.Rating.allCases.map { rating in
            scheduler.review(memory, rating: rating, at: at).memory.due ?? at
        }
        #expect(Set(due).count == 4, "ratings collapsed on a mature card: \(due)")
    }

    // MARK: - Backlog

    /// The sentence that decides whether someone comes back tomorrow.
    @Test("The backlog notice states the cap and says nothing is lost")
    func backlogWording() {
        let notice = ReviewScreenModel.BacklogNotice(due: 140, showing: 40, spreadOverDays: 4)
        #expect(notice.message.contains("140 due"))
        #expect(notice.message.contains("showing 40 today"))
        #expect(notice.message.contains("4 days"))
        #expect(notice.message.contains("nothing is lost"))
    }

    @Test("A single leftover day is not pluralised")
    func backlogSingular() {
        let notice = ReviewScreenModel.BacklogNotice(due: 45, showing: 40, spreadOverDays: 1)
        #expect(notice.message.contains("over 1 day."))
    }

    // MARK: - Summary

    @Test("The summary reports recall, not raw counts")
    func summaryAccuracy() {
        let summary = ReviewScreenModel.Summary(reviewed: 10, againCount: 2, remaining: 0)
        #expect(abs(summary.accuracy - 0.8) < 1e-9)
        #expect(summary.headline.contains("80%"))
        #expect(summary.nextAction.contains("everything due"))
    }

    @Test("Deferred cards are described as waiting, not as a debt")
    func summaryWithRemaining() {
        let summary = ReviewScreenModel.Summary(reviewed: 40, againCount: 5, remaining: 100)
        #expect(summary.nextAction.contains("100 more"))
        #expect(summary.nextAction.contains("whenever you want"))
    }

    @Test("A session with nothing reviewed does not divide by zero")
    func emptySummary() {
        let summary = ReviewScreenModel.Summary(reviewed: 0, againCount: 0, remaining: 0)
        #expect(summary.accuracy == 0)
        #expect(summary.headline == "Nothing reviewed.")
    }

    // MARK: - Card metadata

    @Test("A never-reviewed card reads as new with no last-seen")
    func newCardLabels() {
        #expect(ReviewScreenModel.seenLabel(reps: 0) == "new")
        #expect(ReviewScreenModel.lastSeenLabel(lastReview: nil, now: now) == nil)
    }

    @Test("A reviewed card reports how long ago")
    func seenLabels() {
        #expect(ReviewScreenModel.seenLabel(reps: 4) == "seen 4×")
        #expect(ReviewScreenModel.lastSeenLabel(
            lastReview: now.addingTimeInterval(-12 * 86_400), now: now) == "last 12d ago")
        #expect(ReviewScreenModel.lastSeenLabel(
            lastReview: now.addingTimeInterval(-3_600), now: now) == "last today")
    }

    @Test("Only the recap and the caught-up state count as finished")
    func finishedStates() {
        let progress = ReviewScreenModel.Progress(done: 0, total: 0, elapsed: 0)
        #expect(!ReviewScreenModel(stage: .loading, progress: progress).isFinished)
        #expect(ReviewScreenModel(stage: .done(.init(reviewed: 1, againCount: 0, remaining: 0)),
                                  progress: progress).isFinished)
        #expect(ReviewScreenModel(stage: .allCaught(nextDue: nil),
                                  progress: progress).isFinished)
    }
}
