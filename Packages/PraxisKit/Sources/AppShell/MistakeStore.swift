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
    public private(set) var patternDetail: PatternDetailModel?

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
            // Clustering runs now (ADR-024), so an empty PATTERNS section means one of two
            // different things and the screen has to say which. Either nothing has repeated
            // yet — good news — or everything here was categorised from timing, and a
            // heuristic summary describes how an answer was given rather than what was
            // misunderstood, so there is no text to group.
            clusteringUnavailable: patterns.isEmpty ? Self.whyNoPatterns(inWindow) : nil)
    }

    /// Why the patterns section is empty, when it is.
    static func whyNoPatterns(_ mistakes: [Mistake]) -> String? {
        let clusterable = mistakes.filter {
            LexicalVectoriser.isClusterable(classifiedBy: $0.classifiedBy)
        }
        if mistakes.isEmpty { return nil }
        if clusterable.isEmpty {
            return "None of these were read by a model, so there's no description of the "
                 + "mistake to group — only how long you took. Patterns need the former."
        }
        if clusterable.count < 2 {
            return "Only one mistake so far has a description to group. Patterns need at "
                 + "least two that resemble each other."
        }
        return "Nothing has repeated closely enough to be a pattern yet."
    }

    /// Builds S09 for one pattern, or clears it when the pattern is gone.
    ///
    /// **This is the first thing in the app that has ever called `RemediationPolicy`.** The
    /// policy has shipped since the M6 domain landed, with its own tests, and nothing
    /// consumed it — the decision it makes (drill, re-teach, or leave alone) is exactly the
    /// question a pattern detail screen exists to answer, so it is decided here rather than
    /// re-derived in the view.
    public func loadPattern(id: Int64) async {
        let now = clock.now
        // `try?` flattens the repository's optional, so a missing pattern and a failed read
        // land in the same branch. Both mean the same thing to this screen: nothing to show.
        guard let pattern = try? await mistakes.pattern(id: id) else {
            patternDetail = nil
            return
        }
        let members = (try? await mistakes.mistakes(patternID: id)) ?? []

        var conceptNames: [Int64: String] = [:]
        for conceptID in Set(members.compactMap(\.conceptID)) {
            conceptNames[conceptID] = (try? await knowledge.concept(id: conceptID))??.name
        }
        var skillName: String?
        if let skillID = pattern.skillID {
            skillName = (try? await knowledge.skills())?.first { $0.id == skillID }?.name
        }

        // The concept most of the instances share, which is what a drill or a re-teach would
        // be aimed at. Nil when they are spread across concepts — a pattern that spans four
        // topics has no single thing to re-teach.
        let conceptID = Self.dominantConcept(members)

        patternDetail = PatternDetailModel(
            label: pattern.label,
            category: pattern.category,
            skillName: skillName,
            occurrences: pattern.occurrences,
            firstSeenLabel: Self.relative(pattern.firstSeenAt.date, now: now),
            lastSeenLabel: Self.relative(pattern.lastSeenAt.date, now: now),
            trend: pattern.trend,
            trendSampleSize: pattern.trendSampleSize,
            isResolved: pattern.isResolved,
            remedy: .init(RemediationPolicy().action(for: pattern, conceptID: conceptID),
                          category: pattern.category),
            instances: members.map { mistake in
                .init(id: mistake.id, summary: mistake.summary, category: mistake.category,
                      conceptName: mistake.conceptID.flatMap { conceptNames[$0] } ?? nil,
                      whenLabel: Self.relative(mistake.createdAt.date, now: now),
                      isApproximate: mistake.classifiedBy == "heuristic",
                      isUserSet: mistake.userOverride)
            },
            weekly: Self.weekly(members, now: now))
    }

    /// The concept a majority of instances sit on, or nil when they are spread out.
    static func dominantConcept(_ members: [Mistake]) -> Int64? {
        let ids = members.compactMap(\.conceptID)
        guard !ids.isEmpty else { return nil }
        let counts = Dictionary(ids.map { ($0, 1) }, uniquingKeysWith: +)
        guard let (best, count) = counts.max(by: { $0.value < $1.value }) else { return nil }
        // A bare plurality is not a target. Aiming a re-teach at a concept that accounts for
        // three of eight instances spends a session segment on the wrong thing.
        return Double(count) / Double(ids.count) > 0.5 ? best : nil
    }

    /// Occurrences per week over the last six, oldest first.
    static func weekly(_ members: [Mistake], now: Date, weeks: Int = 6) -> [Int] {
        guard !members.isEmpty else { return [] }
        var buckets = Array(repeating: 0, count: weeks)
        for member in members {
            let age = now.timeIntervalSince(member.createdAt.date)
            guard age >= 0 else { buckets[weeks - 1] += 1; continue }
            let index = weeks - 1 - Int(age / (7 * 86_400))
            if index >= 0 { buckets[index] += 1 }
        }
        return buckets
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
