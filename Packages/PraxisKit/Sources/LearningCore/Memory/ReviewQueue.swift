import Foundation

/// What to review today, and — just as importantly — what to hold back (`FR-SRS-04`,
/// `FR-SRS-05`).
///
/// FSRS says when a card is *due*. It does not say what to do when 300 of them come due on
/// the same Tuesday because you were away for a fortnight. That question is this type's job,
/// and getting it wrong is how spaced repetition dies: a backlog presented in full is the
/// single most common reason people abandon it, and every day skipped makes the next day's
/// pile worse.
///
/// Pure and time-injected like the rest of `LearningCore` — "what does the queue look like in
/// 90 days" is a test, not a guess.
public struct ReviewQueue: Sendable {

    /// A card, reduced to what scheduling needs.
    public struct Entry: Sendable, Equatable, Identifiable {
        public var id: Int64
        public var conceptID: Int64?
        public var due: Date
        public var stability: Double
        public var lapses: Int
        public var isLeech: Bool
        public var isSuspended: Bool

        public init(id: Int64, conceptID: Int64? = nil, due: Date, stability: Double = 0,
                    lapses: Int = 0, isLeech: Bool = false, isSuspended: Bool = false) {
            self.id = id; self.conceptID = conceptID; self.due = due
            self.stability = stability; self.lapses = lapses
            self.isLeech = isLeech; self.isSuspended = isSuspended
        }
    }

    public struct Settings: Sendable, Equatable {
        /// The most cards to present in one day. User-configurable (`FR-SRS-04`).
        public var dailyLimit: Int
        /// Failures before a card is treated as a leech (`FR-SRS-05`).
        public var leechThreshold: Int
        /// Share of the daily limit reserved for cards due today, so a large backlog can
        /// never crowd out the cards whose schedule is still on track.
        ///
        /// Without this, catching up actively creates the next backlog: yesterday's overdue
        /// cards fill the whole limit, today's slip to overdue, and the pile is self-feeding.
        public var freshReservation: Double

        public init(dailyLimit: Int = 60, leechThreshold: Int = 8,
                    freshReservation: Double = 0.5) {
            self.dailyLimit = dailyLimit
            self.leechThreshold = leechThreshold
            self.freshReservation = freshReservation
        }
    }

    public struct Day: Sendable, Equatable {
        /// What to show, in the order to show it.
        public var cards: [Entry]
        /// Due, but deliberately held back to keep the day's load survivable.
        public var deferred: [Entry]
        /// Failed past the threshold: pulled out of the drill and sent for re-teaching
        /// rather than shown again (`FR-SRS-05`).
        public var leeches: [Entry]
        /// How far behind the schedule is, counting everything overdue.
        public var backlog: Int

        public var isEmpty: Bool { cards.isEmpty }
    }

    public var settings: Settings
    /// Day boundaries come from here, not from `Calendar.current`.
    ///
    /// "Due today" is a calendar question, and `Calendar.current` reads the system time zone
    /// — which would make every scheduling test depend on the machine it runs on. `Clock`
    /// already carries a calendar for exactly this reason; callers pass `clock.calendar`.
    public var calendar: Calendar

    public init(settings: Settings = Settings(), calendar: Calendar? = nil) {
        self.settings = settings
        if let calendar {
            self.calendar = calendar
        } else {
            var utc = Calendar(identifier: .gregorian)
            utc.timeZone = TimeZone(identifier: "UTC") ?? .gmt
            self.calendar = utc
        }
    }

    private func isSameDay(_ a: Date, _ b: Date) -> Bool {
        calendar.isDate(a, inSameDayAs: b)
    }

    /// Builds today's queue from every card in the skill.
    ///
    /// Order within the day is **most overdue first, then lowest stability**. Overdue first
    /// because those are the ones actively being forgotten; lowest stability as the
    /// tie-break because a fragile card reviewed late loses more than a solid one does.
    public func today(_ entries: [Entry], now: Date) -> Day {
        let live = entries.filter { !$0.isSuspended }

        // Leeches are separated before anything else. A card failed eight times does not
        // need a ninth attempt at the same prompt — that is the definition of the problem,
        // and drilling it harder is what made it a leech.
        var leeches: [Entry] = []
        var candidates: [Entry] = []
        for entry in live {
            if entry.isLeech || entry.lapses >= settings.leechThreshold {
                leeches.append(entry)
            } else {
                candidates.append(entry)
            }
        }

        let due = candidates.filter { $0.due <= now }
        let ordered = due.sorted {
            ($0.due, $0.stability, $0.id) < ($1.due, $1.stability, $1.id)
        }

        let backlog = ordered.filter { !isSameDay($0.due, now) && $0.due < now }.count

        guard ordered.count > settings.dailyLimit else {
            return Day(cards: ordered, deferred: [], leeches: leeches, backlog: backlog)
        }

        // Over the limit: split the day so overdue work and on-schedule work both get a
        // share, rather than letting whichever is larger take everything.
        let (overdue, fresh) = ordered.partitioned { !isSameDay($0.due, now) }
        let freshSlots = min(fresh.count,
                             Int((Double(settings.dailyLimit) * settings.freshReservation)
                                 .rounded(.down)))
        let overdueSlots = settings.dailyLimit - freshSlots

        var chosen = Array(overdue.prefix(overdueSlots))
        chosen += fresh.prefix(freshSlots)
        // If one side had fewer than its share, give the remainder to the other rather than
        // leaving the day short of the limit the user asked for.
        if chosen.count < settings.dailyLimit {
            let taken = Set(chosen.map(\.id))
            chosen += ordered.filter { !taken.contains($0.id) }
                             .prefix(settings.dailyLimit - chosen.count)
        }

        let takenIDs = Set(chosen.map(\.id))
        return Day(cards: chosen.sorted { ($0.due, $0.stability, $0.id)
                                        < ($1.due, $1.stability, $1.id) },
                   deferred: ordered.filter { !takenIDs.contains($0.id) },
                   leeches: leeches,
                   backlog: backlog)
    }

    /// How many cards come due on each of the next `days` days, today first.
    ///
    /// Drives Today's forecast and the retention curve in Insights. Counts what FSRS
    /// scheduled, **not** what the daily limit would let through — the point of a forecast is
    /// to show a spike coming so it can be smoothed before it arrives, and a forecast already
    /// clamped to the limit would show a flat line right up until the backlog appeared.
    public func forecast(_ entries: [Entry], from now: Date, days: Int = 14) -> [Int] {
        guard days > 0 else { return [] }
        var counts = Array(repeating: 0, count: days)
        let startOfToday = calendar.startOfDay(for: now)

        for entry in entries where !entry.isSuspended && !entry.isLeech {
            let offset = Int((entry.due.timeIntervalSince(startOfToday) / 86_400)
                             .rounded(.down))
            // Everything overdue lands on today — that is when the user will meet it.
            counts[min(max(offset, 0), days - 1)] += 1
        }
        return counts
    }
}

extension Array {
    /// Splits into (matching, rest), preserving order in both.
    func partitioned(by predicate: (Element) -> Bool) -> ([Element], [Element]) {
        var matching: [Element] = []
        var rest: [Element] = []
        for element in self {
            if predicate(element) { matching.append(element) } else { rest.append(element) }
        }
        return (matching, rest)
    }
}
