import Foundation
import LearningCore

/// Everything S07 renders, derived once (`docs/05 § S07`).
///
/// Two things here are the screen rather than decoration.
///
/// **The intervals live on the rating buttons**, computed by the real scheduler before the
/// user chooses. Honest self-rating is the only input FSRS has, and someone who cannot see
/// that "Hard" means two days and "Good" means six has no basis for being honest — they are
/// guessing at a black box, and the schedule quietly degrades.
///
/// **The backlog is stated, with the reassurance attached.** 140 cards due after a week away
/// is the moment people quit, and it is entirely a UI problem: the queue is already capped by
/// `ReviewQueue`, so the screen's job is to say so plainly instead of showing a number that
/// looks like a debt.
public struct ReviewScreenModel: Sendable, Equatable {

    public enum Stage: Sendable, Equatable {
        case loading
        /// Front showing, answer hidden. The recall attempt is the whole point.
        case asking(Card)
        /// Answer revealed, rating buttons live.
        case rating(Card)
        case done(Summary)
        /// Nothing due. Stated as a good thing, because it is one.
        case allCaught(nextDue: String?)
    }

    public struct Card: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let front: String
        public let back: String
        /// "DSA › Shortest paths"
        public let breadcrumb: String
        /// "seen 4×"
        public let seenLabel: String
        /// "last 12d ago", or nil on a first review.
        public let lastSeenLabel: String?
        /// One per rating, in Again/Hard/Good/Easy order, each carrying the interval it
        /// would produce.
        public let ratings: [RatingChoice]

        public init(id: Int64, front: String, back: String, breadcrumb: String,
                    seenLabel: String, lastSeenLabel: String?, ratings: [RatingChoice]) {
            self.id = id; self.front = front; self.back = back
            self.breadcrumb = breadcrumb; self.seenLabel = seenLabel
            self.lastSeenLabel = lastSeenLabel; self.ratings = ratings
        }
    }

    public struct RatingChoice: Sendable, Equatable, Identifiable {
        public let rating: FSRS.Rating
        /// "Again", "Hard", "Good", "Easy".
        public let label: String
        /// What choosing it schedules: "<1m", "2d", "6d", "14d".
        public let interval: String
        /// The keyboard shortcut, 1–4.
        public let shortcut: Int

        public var id: Int { rating.rawValue }

        public init(rating: FSRS.Rating, label: String, interval: String, shortcut: Int) {
            self.rating = rating; self.label = label
            self.interval = interval; self.shortcut = shortcut
        }
    }

    public struct Progress: Sendable, Equatable {
        public let done: Int
        public let total: Int
        public let elapsed: TimeInterval

        public init(done: Int, total: Int, elapsed: TimeInterval) {
            self.done = done; self.total = total; self.elapsed = elapsed
        }

        public var fraction: Double {
            total == 0 ? 0 : min(Double(done) / Double(total), 1)
        }
        public var label: String { "\(done) / \(total)" }
        public var elapsedLabel: String {
            let total = Int(elapsed)
            return String(format: "%d:%02d", total / 60, total % 60)
        }
    }

    public struct Summary: Sendable, Equatable {
        public let reviewed: Int
        public let againCount: Int
        public let remaining: Int

        public init(reviewed: Int, againCount: Int, remaining: Int) {
            self.reviewed = reviewed; self.againCount = againCount; self.remaining = remaining
        }

        public var accuracy: Double {
            reviewed == 0 ? 0 : Double(reviewed - againCount) / Double(reviewed)
        }

        public var headline: String {
            reviewed == 0
                ? "Nothing reviewed."
                : "\(reviewed) reviewed, \(Int((accuracy * 100).rounded()))% recalled."
        }

        public var nextAction: String {
            remaining > 0
                ? "\(remaining) more are due — they'll be waiting whenever you want them."
                : "That's everything due today."
        }
    }

    /// Set when the day was capped. `nil` when everything due is being shown.
    ///
    /// A struct rather than a formatted string so the view can lay it out and the wording
    /// stays testable — this is the sentence that decides whether someone comes back
    /// tomorrow.
    public struct BacklogNotice: Sendable, Equatable {
        public let due: Int
        public let showing: Int
        public let spreadOverDays: Int

        public init(due: Int, showing: Int, spreadOverDays: Int) {
            self.due = due; self.showing = showing; self.spreadOverDays = spreadOverDays
        }

        public var message: String {
            "\(due) due — showing \(showing) today, the rest spread over "
            + "\(spreadOverDays) day\(spreadOverDays == 1 ? "" : "s"). "
            + "This is fine; nothing is lost."
        }
    }

    public let stage: Stage
    public let progress: Progress
    public let backlog: BacklogNotice?
    /// Cards pulled out of the drill for re-teaching (`FR-SRS-05`), surfaced so they are not
    /// silently dropped.
    public let leechCount: Int

    public init(stage: Stage, progress: Progress, backlog: BacklogNotice? = nil,
                leechCount: Int = 0) {
        self.stage = stage
        self.progress = progress
        self.backlog = backlog
        self.leechCount = leechCount
    }

    public var isFinished: Bool {
        if case .done = stage { return true }
        if case .allCaught = stage { return true }
        return false
    }

    // MARK: - Formatting

    /// How an interval reads on a rating button.
    ///
    /// Sub-day intervals matter here: the difference between "<1m" and "10m" is the
    /// difference between "I have to do this again right now" and "later in this sitting",
    /// and rounding both to "0d" would make Again and Hard look identical at the moment the
    /// user is choosing between them.
    public static func intervalLabel(seconds: TimeInterval) -> String {
        switch seconds {
        case ..<60: "<1m"
        case ..<3_600: "\(Int((seconds / 60).rounded()))m"
        case ..<86_400: "\(Int((seconds / 3_600).rounded()))h"
        case ..<(30 * 86_400): "\(Int((seconds / 86_400).rounded()))d"
        case ..<(365 * 86_400): "\(Int((seconds / (30 * 86_400)).rounded()))mo"
        default: "\(Int((seconds / (365 * 86_400)).rounded()))y"
        }
    }

    public static func label(for rating: FSRS.Rating) -> String {
        switch rating {
        case .again: "Again"
        case .hard: "Hard"
        case .good: "Good"
        case .easy: "Easy"
        }
    }

    /// Builds the four rating buttons by asking the real scheduler what each would do.
    ///
    /// Four full FSRS evaluations per card, which is free — it is arithmetic on six numbers —
    /// and means the label can never drift from what pressing the button actually schedules.
    public static func ratings(for memory: FSRS.Memory, scheduler: FSRS.Scheduler,
                               now: Date) -> [RatingChoice] {
        FSRS.Rating.allCases.map { rating in
            let result = scheduler.review(memory, rating: rating, at: now)
            let seconds = (result.memory.due ?? now).timeIntervalSince(now)
            return RatingChoice(rating: rating,
                                label: label(for: rating),
                                interval: intervalLabel(seconds: seconds),
                                shortcut: rating.rawValue)
        }
    }

    /// "seen 4×" / "new"
    public static func seenLabel(reps: Int) -> String {
        reps == 0 ? "new" : "seen \(reps)×"
    }

    /// "last 12d ago", or nil if never reviewed.
    public static func lastSeenLabel(lastReview: Date?, now: Date) -> String? {
        guard let lastReview else { return nil }
        let days = Int((now.timeIntervalSince(lastReview) / 86_400).rounded(.down))
        if days <= 0 { return "last today" }
        return "last \(days)d ago"
    }
}
