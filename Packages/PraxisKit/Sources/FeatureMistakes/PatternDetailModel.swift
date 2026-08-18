import Foundation
import LearningCore

/// Everything S09 renders.
///
/// **There is no wireframe for this screen** — `docs/05` lists it in the table and never
/// draws it. So it is designed from the requirements it has to satisfy: `FR-MIS-05`
/// (occurrences, first and last, trend with its sample size), `FR-MIS-06` (no trend below
/// five occurrences), `FR-MIS-07` (launch a targeted drill), and `FR-MIS-08` (reclassify or
/// dismiss any of the instances).
///
/// The organising question is **what should I do about this**, not *what is this*. A detail
/// screen that only describes a pattern leaves the learner to work out the remedy, and the
/// app already knows it: `RemediationPolicy` decides between drilling, re-teaching and
/// leaving it alone, and this is the first thing that has ever called it.
///
/// The distinction it draws is the one that matters most here. **Drilling a conceptual gap
/// does not close it** — more questions on something you have misunderstood produce more
/// wrong answers and more evidence of the same misunderstanding, so the learner works harder
/// and the graph does not move. Those patterns get a re-teach instead. And a pattern that is
/// already improving gets left alone, which is a real answer rather than an absence of one.
public struct PatternDetailModel: Sendable, Equatable {

    /// What to do, already decided, in the words the learner reads.
    public struct Remedy: Sendable, Equatable {
        public enum Kind: String, Sendable, Equatable { case drill, reteach, leaveAlone }
        public let kind: Kind
        /// The button, or `nil` when the remedy is to do nothing.
        public let actionLabel: String?
        public let headline: String
        public let detail: String

        public init(kind: Kind, actionLabel: String?, headline: String, detail: String) {
            self.kind = kind; self.actionLabel = actionLabel
            self.headline = headline; self.detail = detail
        }

        /// Built from the shipped policy rather than from a second copy of its rules here.
        public init(_ action: RemediationPolicy.Action, category: MistakeCategory) {
            switch action {
            case .drill(_, let items):
                self.init(kind: .drill, actionLabel: "Drill \(items) questions",
                          headline: "Practise it",
                          detail: "You understand this — the execution is what slips. A short "
                                + "targeted set is the fastest way to close that.")
            case .reteach:
                self.init(kind: .reteach, actionLabel: "Re-teach this",
                          headline: "Learn it again, differently",
                          // The reason is the whole point: without it, "re-teach" looks like
                          // a slower drill and the learner picks the drill.
                          detail: "More questions won't fix this one. It's \(category.label) — "
                                + "practising a misunderstanding produces more evidence of the "
                                + "misunderstanding, not less of it.")
            case .leaveAlone(let why):
                self.init(kind: .leaveAlone, actionLabel: nil,
                          headline: "Nothing to do yet",
                          detail: why.prefix(1).uppercased() + why.dropFirst() + ".")
            }
        }
    }

    public struct Instance: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let summary: String
        public let category: MistakeCategory
        public let conceptName: String?
        public let whenLabel: String
        public let isApproximate: Bool
        public let isUserSet: Bool

        public init(id: Int64, summary: String, category: MistakeCategory,
                    conceptName: String?, whenLabel: String,
                    isApproximate: Bool, isUserSet: Bool = false) {
            self.id = id; self.summary = summary; self.category = category
            self.conceptName = conceptName; self.whenLabel = whenLabel
            self.isApproximate = isApproximate; self.isUserSet = isUserSet
        }
    }

    public let label: String
    public let category: MistakeCategory
    public let skillName: String?
    public let occurrences: Int
    public let firstSeenLabel: String
    public let lastSeenLabel: String
    public let trend: MistakePattern.Trend
    public let trendSampleSize: Int
    /// The threshold `FR-MIS-06` sets, so the screen can say how far off a trend is rather
    /// than only that there isn't one.
    public let trendMinimum: Int
    public let isResolved: Bool
    public let remedy: Remedy
    public let instances: [Instance]
    /// Occurrences per week, oldest first.
    public let weekly: [Int]

    public init(label: String, category: MistakeCategory, skillName: String?,
                occurrences: Int, firstSeenLabel: String, lastSeenLabel: String,
                trend: MistakePattern.Trend, trendSampleSize: Int,
                trendMinimum: Int = TrendDetector.minimumOccurrences,
                isResolved: Bool = false, remedy: Remedy,
                instances: [Instance] = [], weekly: [Int] = []) {
        self.label = label; self.category = category; self.skillName = skillName
        self.occurrences = occurrences
        self.firstSeenLabel = firstSeenLabel; self.lastSeenLabel = lastSeenLabel
        self.trend = trend; self.trendSampleSize = trendSampleSize
        self.trendMinimum = trendMinimum; self.isResolved = isResolved
        self.remedy = remedy; self.instances = instances; self.weekly = weekly
    }

    public var hasDirection: Bool { trend != .unknown }

    /// `FR-MIS-06`, and it says *how much more* is needed rather than only refusing.
    /// "Not enough data" with no number is a dead end; "two more" is a thing you can reach.
    public var trendLabel: String {
        guard hasDirection else {
            let short = max(trendMinimum - occurrences, 0)
            return short == 0
                ? "not enough data for a trend yet"
                : "not enough for a trend — \(short) more \(short == 1 ? "occurrence" : "occurrences") needed"
        }
        return "\(trend.label), over \(trendSampleSize) occurrences"
    }

    /// How many occurrences are not in the list below.
    ///
    /// Shown so the count above and the list under it never silently disagree. Deliberately
    /// **does not say why**: the usual cause is a dismissal, but the query is also capped, so
    /// "3 dismissed" would be a claim this type cannot support on a pattern with a hundred
    /// instances.
    public var hiddenInstanceCount: Int { max(occurrences - instances.count, 0) }
}
