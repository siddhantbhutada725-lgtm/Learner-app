import Foundation
import LearningCore
import Persistence
import FeatureMistakes
import OSLog

/// Builds S08 and applies what the learner does to it (`FR-MIS-07`, `FR-MIS-08`).
///
/// The screen's honesty depends on two counts this store is the only place able to compute:
/// how many rows rest on timing alone, and **how many wrong answers produced no row at
/// all**. The second is the important one — `MistakeClassifier` declines rather than
/// guessing, so the list is systematically shorter than the list of wrong answers, and a
/// screen that did not say so would read as a complete record of your errors while quietly
/// being a partial one.
@MainActor
@Observable
public final class MistakeStore {
    private let mistakes: MistakeRepository
    private let knowledge: KnowledgeRepository
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "mistakes")

    public private(set) var screen: MistakesScreenModel?

    public init(mistakes: MistakeRepository, knowledge: KnowledgeRepository,
                clock: any Clock) {
        self.mistakes = mistakes
        self.knowledge = knowledge
        self.clock = clock
    }

    /// Rebuilds the screen. Cheap enough to call on every appearance.
    public func load(skillID: Int64? = nil, windowDays: Int = 90) async {
        let now = clock.now
        let since = now.addingTimeInterval(-Double(windowDays) * 86_400)

        let all = (try? await mistakes.mistakes(skillID: skillID, limit: 500)) ?? []
        let inWindow = all.filter { $0.createdAt.date >= since }
        let patterns = (try? await mistakes.patterns(skillID: skillID)) ?? []

        var conceptNames: [Int64: String] = [:]
        for conceptID in Set(inWindow.compactMap(\.conceptID)) {
            conceptNames[conceptID] = (try? await knowledge.concept(id: conceptID))??.name
        }
        var skillNames: [Int64: String] = [:]
        for id in Set(patterns.compactMap(\.skillID)) {
            skillNames[id] = (try? await knowledge.skills())?.first { $0.id == id }?.name
        }

        // Counted in the taxonomy's own order, not by frequency, so the shape of the bars
        // is comparable between visits rather than reshuffling as counts change.
        let counts = MistakeCategory.allCases.compactMap { category -> MistakesScreenModel.CategoryCount? in
            let count = inWindow.filter { $0.category == category }.count
            return count > 0 ? .init(category: category, count: count) : nil
        }

        screen = MistakesScreenModel(
            windowLabel: "\(skillID == nil ? "All skills" : "This skill") · last \(windowDays) days",
            patterns: patterns.map { pattern in
                .init(id: pattern.id, label: pattern.label, category: pattern.category,
                      occurrences: pattern.occurrences, trend: pattern.trend,
                      trendSampleSize: pattern.trendSampleSize,
                      skillName: pattern.skillID.flatMap { skillNames[$0] } ?? nil,
                      firstSeenLabel: Self.relative(pattern.firstSeenAt.date, now: now),
                      lastSeenLabel: Self.relative(pattern.lastSeenAt.date, now: now),
                      isResolved: pattern.isResolved)
            },
            categoryCounts: counts,
            recent: inWindow.prefix(20).map { mistake in
                .init(id: mistake.id, summary: mistake.summary, category: mistake.category,
                      conceptName: mistake.conceptID.flatMap { conceptNames[$0] } ?? nil,
                      whenLabel: Self.relative(mistake.createdAt.date, now: now),
                      // `classified_by` is the model id when one read the answer, and the
                      // literal "heuristic" when only timing did.
                      isApproximate: mistake.classifiedBy == "heuristic",
                      isUserSet: mistake.userOverride)
            },
            unclassifiedCount: (try? await mistakes.unclassifiedCount(
                skillID: skillID, since: Timestamp(since))) ?? 0,
            // ADR-024: nothing produces the vectors `PatternClusterer` needs yet, so an empty
            // PATTERNS section means "not running", not "nothing repeats". Saying which is
            // the difference between an empty state and a silent one.
            clusteringUnavailable: patterns.isEmpty
                ? "Grouping mistakes into patterns isn't running yet, so repeats aren't "
                + "collected here."
                : nil)
    }

    // MARK: - What the learner does to it

    /// `FR-MIS-08`. Their call is permanent from the moment they make it.
    public func recategorise(mistakeID: Int64, as category: MistakeCategory,
                             skillID: Int64? = nil) async {
        try? await mistakes.recategorise(mistakeID: mistakeID, as: category)
        await load(skillID: skillID)
    }

    public func dismiss(mistakeID: Int64, skillID: Int64? = nil) async {
        try? await mistakes.dismiss(mistakeID: mistakeID)
        await load(skillID: skillID)
    }

    /// "2 days ago", "yesterday", "3 Jun". Deliberately not a `RelativeDateTimeFormatter`
    /// for old dates: "3 months ago" is worse than the date when you are looking for when a
    /// pattern started.
    static func relative(_ date: Date, now: Date) -> String {
        let days = Int(now.timeIntervalSince(date) / 86_400)
        switch days {
        case ..<0:  return "just now"
        case 0:     return "today"
        case 1:     return "yesterday"
        case 2...6: return "\(days) days ago"
        default:
            return date.formatted(.dateTime.day().month(.abbreviated))
        }
    }
}
