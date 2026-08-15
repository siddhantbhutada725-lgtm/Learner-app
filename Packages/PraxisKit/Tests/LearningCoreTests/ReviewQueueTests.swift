import Testing
import Foundation
@testable import LearningCore

/// `FR-SRS-04` (load smoothing) and `FR-SRS-05` (leeches).
///
/// The cases that matter here are the ones nobody hits until month three: a fortnight away,
/// a card failed nine times, a day where everything comes due at once. All of them are a
/// test rather than a wait, which is the entire reason `LearningCore` takes an injected
/// clock.
@Suite("Review queue")
struct ReviewQueueTests {

    private let now = Date(timeIntervalSince1970: 1_767_225_600)   // 2026-01-01T00:00:00Z
    private let queue = ReviewQueue()

    private func entry(_ id: Int64, dueDays: Double, stability: Double = 10,
                       lapses: Int = 0, isLeech: Bool = false,
                       isSuspended: Bool = false) -> ReviewQueue.Entry {
        .init(id: id, due: now.addingTimeInterval(dueDays * 86_400), stability: stability,
              lapses: lapses, isLeech: isLeech, isSuspended: isSuspended)
    }

    @Test("Only cards actually due are offered")
    func onlyDue() {
        let day = queue.today([entry(1, dueDays: -1), entry(2, dueDays: 0),
                               entry(3, dueDays: 1), entry(4, dueDays: 30)], now: now)
        #expect(day.cards.map(\.id) == [1, 2])
    }

    @Test("Suspended cards never appear")
    func suspendedExcluded() {
        let day = queue.today([entry(1, dueDays: -1, isSuspended: true),
                               entry(2, dueDays: -1)], now: now)
        #expect(day.cards.map(\.id) == [2])
    }

    /// `FR-SRS-05`. A card failed eight times is not a card that needs a ninth attempt.
    @Test("Leeches are pulled out of the drill, not shown again")
    func leechesAreRouted() {
        let day = queue.today([entry(1, dueDays: -1, lapses: 8),
                               entry(2, dueDays: -1, lapses: 7),
                               entry(3, dueDays: -1, isLeech: true)], now: now)
        #expect(day.cards.map(\.id) == [2], "a leech reached the drill")
        #expect(Set(day.leeches.map(\.id)) == [1, 3])
    }

    @Test("The most overdue comes first, fragile cards before solid ones")
    func ordering() {
        let day = queue.today([entry(1, dueDays: -1, stability: 50),
                               entry(2, dueDays: -5, stability: 50),
                               entry(3, dueDays: -5, stability: 2)], now: now)
        // -5 days before -1 day; within the same instant, lower stability first.
        #expect(day.cards.map(\.id) == [3, 2, 1])
    }

    /// `FR-SRS-04`. The backlog is spread forward rather than presented in full.
    @Test("A fortnight away does not produce a 300-card day")
    func backlogIsCapped() {
        let entries = (1...300).map { entry(Int64($0), dueDays: -Double($0 % 14) - 1) }
        let day = queue.today(entries, now: now)

        #expect(day.cards.count == queue.settings.dailyLimit)
        #expect(day.deferred.count == 300 - queue.settings.dailyLimit)
        #expect(day.backlog == 300)
    }

    /// The failure mode that makes catching up impossible: yesterday's overdue cards take
    /// the whole limit, today's slip to overdue, and tomorrow is worse.
    @Test("A backlog cannot crowd out the cards still on schedule")
    func freshWorkIsReserved() {
        let overdue = (1...200).map { entry(Int64($0), dueDays: -10) }
        let fresh = (201...260).map { entry(Int64($0), dueDays: 0) }
        let day = queue.today(overdue + fresh, now: now)

        let served = Set(day.cards.map(\.id))
        let freshServed = served.filter { $0 >= 201 }.count
        #expect(freshServed > 0, "every on-schedule card was crowded out by the backlog")
        #expect(freshServed >= queue.settings.dailyLimit / 4,
                "only \(freshServed) of the day went to cards still on schedule")
        #expect(day.cards.count == queue.settings.dailyLimit)
    }

    /// The reservation is a floor for fresh work, not a quota that wastes the day.
    @Test("With little fresh work the overdue pile still fills the day")
    func reservationDoesNotWasteSlots() {
        let overdue = (1...200).map { entry(Int64($0), dueDays: -10) }
        let day = queue.today(overdue + [entry(999, dueDays: 0)], now: now)
        #expect(day.cards.count == queue.settings.dailyLimit)
    }

    @Test("A day under the limit is served whole, with nothing deferred")
    func underLimit() {
        let day = queue.today((1...10).map { entry(Int64($0), dueDays: -1) }, now: now)
        #expect(day.cards.count == 10)
        #expect(day.deferred.isEmpty)
    }

    // MARK: - Forecast

    @Test("The forecast counts what FSRS scheduled, day by day")
    func forecastBuckets() {
        let counts = queue.forecast([entry(1, dueDays: 0), entry(2, dueDays: 0.5),
                                     entry(3, dueDays: 1), entry(4, dueDays: 3),
                                     entry(5, dueDays: 100)], from: now, days: 5)
        #expect(counts == [2, 1, 0, 1, 1], "got \(counts)")
    }

    /// Deliberately unclamped: a forecast already trimmed to the daily limit would show a
    /// flat line right up until the backlog arrived, which is the one thing it exists to
    /// warn about.
    @Test("The forecast is not clamped to the daily limit")
    func forecastShowsTheSpike() {
        let entries = (1...500).map { entry(Int64($0), dueDays: 3) }
        let counts = queue.forecast(entries, from: now, days: 7)
        #expect(counts[3] == 500)
    }

    @Test("Overdue cards land on today in the forecast")
    func forecastFoldsOverdueForward() {
        let counts = queue.forecast([entry(1, dueDays: -30), entry(2, dueDays: -1)],
                                    from: now, days: 3)
        #expect(counts == [2, 0, 0])
    }

    @Test("Leeches and suspended cards are not forecast as work")
    func forecastExcludesWhatWillNotBeShown() {
        let counts = queue.forecast([entry(1, dueDays: 1, isLeech: true),
                                     entry(2, dueDays: 1, isSuspended: true),
                                     entry(3, dueDays: 1)], from: now, days: 3)
        #expect(counts == [0, 1, 0])
    }

    // MARK: - Ninety days out

    /// The question the injected clock exists to answer, run against the real scheduler
    /// rather than against hand-written due dates: does a steady daily habit stay inside a
    /// sane daily load, or does it quietly compound into an unpayable backlog?
    @Test("Ninety days of honest reviewing stays inside the daily limit")
    func ninetyDays() {
        let scheduler = FSRS.Scheduler()
        var memories = (0..<40).map { _ in FSRS.Memory() }
        var reviewedAt = now
        var worstDay = 0

        for _ in 0..<90 {
            let entries = memories.enumerated().map { index, memory in
                ReviewQueue.Entry(id: Int64(index),
                                  due: memory.due ?? reviewedAt,
                                  stability: memory.stability ?? 0,
                                  lapses: memory.lapses)
            }
            let day = queue.today(entries, now: reviewedAt)
            worstDay = max(worstDay, day.cards.count + day.deferred.count)

            // Answers "good" most of the time, "again" every seventh — a real-ish learner.
            for (offset, card) in day.cards.enumerated() {
                let index = Int(card.id)
                let rating: FSRS.Rating = offset % 7 == 6 ? .again : .good
                memories[index] = scheduler.review(memories[index], rating: rating,
                                                   at: reviewedAt).memory
            }
            reviewedAt = reviewedAt.addingTimeInterval(86_400)
        }

        // 40 cards reviewed honestly must never pile up past a day's capacity — if this
        // fails, intervals are not growing and the scheduler is wrong somewhere.
        #expect(worstDay <= queue.settings.dailyLimit,
                "peak day reached \(worstDay) cards from a 40-card deck")
    }
}
