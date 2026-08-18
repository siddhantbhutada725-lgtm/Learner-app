import Foundation
import LearningCore

/// Everything S08 renders (`docs/05 § S08`).
///
/// The screen's job is to show you your own recurring errors, and its hardest problem is
/// that on this machine **most of what it has to show is uncertain**. Two facts shape every
/// decision here, and neither is in the wireframe:
///
/// 1. `classify_mistake` measures at 18% macro on the local tier and answers a constant
///    (`docs/17 § R7`), so most rows arrive from `MistakeHeuristic` — a reading of timing
///    and confidence by something that never saw the answer. Those must be marked.
/// 2. The classifier declines rather than guessing, so **the list is not the list of wrong
///    answers**. Saying how many were left uninterpreted is the difference between a partial
///    record and one that looks complete.
///
/// A screen that presented both as settled fact would be the thing `docs/00` calls the
/// failure mode of learning apps: confident output that teaches you to distrust it.
public struct MistakesScreenModel: Sendable, Equatable {

    public struct Pattern: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let label: String
        public let category: MistakeCategory
        public let occurrences: Int
        public let trend: MistakePattern.Trend
        /// How many occurrences the trend was computed over. Shown whenever a direction is
        /// claimed, because a direction without its sample size is a claim you cannot check.
        public let trendSampleSize: Int
        public let skillName: String?
        public let firstSeenLabel: String
        public let lastSeenLabel: String
        public let isResolved: Bool
        /// Occurrences per week, oldest first. Empty when there is not enough history.
        public let weekly: [Int]

        public init(id: Int64, label: String, category: MistakeCategory, occurrences: Int,
                    trend: MistakePattern.Trend, trendSampleSize: Int,
                    skillName: String?, firstSeenLabel: String, lastSeenLabel: String,
                    isResolved: Bool = false, weekly: [Int] = []) {
            self.id = id; self.label = label; self.category = category
            self.occurrences = occurrences; self.trend = trend
            self.trendSampleSize = trendSampleSize; self.skillName = skillName
            self.firstSeenLabel = firstSeenLabel; self.lastSeenLabel = lastSeenLabel
            self.isResolved = isResolved; self.weekly = weekly
        }

        /// `FR-MIS-06`. Never an arrow on too small a sample — with one user most patterns
        /// sit below the threshold for a long time, and a confident direction on n=3 is how
        /// an app teaches you to distrust it.
        public var trendLabel: String {
            trend == .unknown ? "not enough data for a trend"
                              : "\(trend.label) · over \(trendSampleSize)"
        }
        public var hasDirection: Bool { trend != .unknown }
    }

    public struct Recent: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let summary: String
        public let category: MistakeCategory
        public let conceptName: String?
        public let whenLabel: String
        /// True when no model read the answer and the category rests on timing and
        /// confidence alone — `classified_by` is `heuristic` rather than a model id.
        public let isApproximate: Bool
        /// True when the learner set the category themselves (`FR-MIS-08`). Outranks
        /// everything and is never overwritten.
        public let isUserSet: Bool

        public init(id: Int64, summary: String, category: MistakeCategory,
                    conceptName: String?, whenLabel: String,
                    isApproximate: Bool, isUserSet: Bool = false) {
            self.id = id; self.summary = summary; self.category = category
            self.conceptName = conceptName; self.whenLabel = whenLabel
            self.isApproximate = isApproximate; self.isUserSet = isUserSet
        }
    }

    public struct CategoryCount: Sendable, Equatable, Identifiable {
        public var id: String { category.rawValue }
        public let category: MistakeCategory
        public let count: Int

        public init(category: MistakeCategory, count: Int) {
            self.category = category; self.count = count
        }
    }

    public let windowLabel: String
    public let patterns: [Pattern]
    public let categoryCounts: [CategoryCount]
    public let recent: [Recent]
    /// Wrong answers in the window that produced no mistake row, because neither the model
    /// nor the signals could say. Surfaced rather than hidden: the alternative is a list
    /// that silently under-reports and looks complete.
    public let unclassifiedCount: Int
    /// Why the PATTERNS section is empty when it is empty for a structural reason rather
    /// than because you have made no repeated mistakes (ADR-024 — no vectoriser yet).
    public let clusteringUnavailable: String?

    public init(windowLabel: String, patterns: [Pattern] = [],
                categoryCounts: [CategoryCount] = [], recent: [Recent] = [],
                unclassifiedCount: Int = 0, clusteringUnavailable: String? = nil) {
        self.windowLabel = windowLabel
        self.patterns = patterns
        self.categoryCounts = categoryCounts
        self.recent = recent
        self.unclassifiedCount = unclassifiedCount
        self.clusteringUnavailable = clusteringUnavailable
    }

    public var isEmpty: Bool {
        patterns.isEmpty && recent.isEmpty && unclassifiedCount == 0
    }

    /// The largest count, for scaling the category bars. Never zero, so the bar maths cannot
    /// divide by it.
    public var categoryPeak: Int { max(categoryCounts.map(\.count).max() ?? 0, 1) }

    public var totalClassified: Int { categoryCounts.reduce(0) { $0 + $1.count } }

    /// How many of the recent rows rest on timing alone. Drives the one honest caveat at the
    /// top of the screen rather than a badge repeated on every row.
    public var approximateCount: Int { recent.filter(\.isApproximate).count }

    /// Shown when it is true, and it is currently true on every machine without a free-tier
    /// cloud key. Deliberately states the consequence, not the mechanism.
    public var approximateNotice: String? {
        guard approximateCount > 0 else { return nil }
        return approximateCount == recent.count
            ? "None of these were read by a model. The category comes from how long you "
            + "took and how sure you were, so treat it as a hint and correct it when it's wrong."
            : "\(approximateCount) of \(recent.count) were categorised from timing alone, "
            + "not by reading the answer."
    }

    /// Shown when wrong answers were left uninterpreted, so the list never reads as complete.
    public var unclassifiedNotice: String? {
        guard unclassifiedCount > 0 else { return nil }
        return "\(unclassifiedCount) other wrong \(unclassifiedCount == 1 ? "answer" : "answers") "
             + "couldn't be categorised, so \(unclassifiedCount == 1 ? "it isn't" : "they aren't") listed."
    }
}
