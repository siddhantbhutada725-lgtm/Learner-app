import Foundation
import LearningCore

/// Everything S15 renders, derived once.
///
/// The plan screen's job is to answer "what am I doing today, and am I behind" in one
/// glance. Both answers are computed here rather than in `body`.
public struct PlanScreenModel: Sendable {

    public struct Day: Sendable, Equatable, Identifiable {
        public let id: Int32
        public let dateKey: DateKey
        public let label: String
        public let weekdayLabel: String
        public let items: [Item]
        public let plannedMinutes: Int
        public let actualMinutes: Int
        public let status: PlanDayStatus
        public let isToday: Bool
        public let isPast: Bool

        public var isRest: Bool { status == .rest }
        public var isEmpty: Bool { items.isEmpty }
        /// 0–1 against the day's own plan. 1 for a rest day: nothing was owed.
        public var completion: Double {
            guard !items.isEmpty else { return 1 }
            return Double(items.filter { $0.status == .done }.count) / Double(items.count)
        }
    }

    public struct Item: Sendable, Equatable, Identifiable {
        public let id: Int64
        public let title: String
        public let kind: PlanItemKind
        public let conceptID: Int64?
        public let estimatedMinutes: Int
        public let status: PlanItemStatus

        public var isDone: Bool { status == .done }
        public var symbolName: String {
            switch kind {
            case .learn: "book"
            case .practice: "dumbbell"
            case .review: "arrow.trianglehead.clockwise"
            case .quiz: "checklist"
            case .project: "hammer"
            case .interview: "person.wave.2"
            }
        }
    }

    public struct Week: Sendable, Equatable, Identifiable {
        public let id: Int
        public let title: String
        public let days: [Day]

        public var plannedMinutes: Int { days.reduce(0) { $0 + $1.plannedMinutes } }
        public var actualMinutes: Int { days.reduce(0) { $0 + $1.actualMinutes } }
    }

    public let skillName: String
    public let weeks: [Week]
    public let today: Day?
    public let rationale: String
    /// "Ordered by <model>" or "Ordered algorithmically". Shown, not hidden — the two
    /// deserve different amounts of scrutiny.
    public let provenance: String
    public let isAlgorithmic: Bool
    public let summary: Summary

    public struct Summary: Sendable, Equatable {
        public let totalItems: Int
        public let doneItems: Int
        public let totalMinutes: Int
        public let horizonDays: Int
        /// Days that were planned, are in the past, and were never touched.
        public let missedDays: Int

        public var completion: Double {
            totalItems > 0 ? Double(doneItems) / Double(totalItems) : 0
        }
        /// Deliberately not phrased as a scold. The plan being behind is information, and a
        /// plan that nags is a plan that gets closed.
        public var driftLabel: String? {
            guard missedDays > 0 else { return nil }
            return "\(missedDays) planned day\(missedDays == 1 ? "" : "s") went by untouched. "
                 + "Regenerating the plan will refit the rest around where you actually are."
        }
    }

    public init(skillName: String, roadmap: Roadmap, days: [PlanDay], today: DateKey,
                calendar: Calendar) {
        self.skillName = skillName
        self.rationale = roadmap.rationale ?? ""
        self.isAlgorithmic = roadmap.isAlgorithmic
        self.provenance = roadmap.isAlgorithmic
            ? "Ordered algorithmically — no model was involved."
            : "Ordered by \(roadmap.generatedBy ?? "a model"), then packed into days here."

        let mapped = days.map { day -> Day in
            Day(id: day.dateKey.value,
                dateKey: day.dateKey,
                label: Self.label(for: day.dateKey, calendar: calendar),
                weekdayLabel: Self.weekday(for: day.dateKey, calendar: calendar),
                items: day.items.map {
                    Item(id: $0.id, title: $0.title, kind: $0.kind, conceptID: $0.conceptID,
                         estimatedMinutes: $0.estimatedMinutes, status: $0.status)
                },
                plannedMinutes: day.plannedMinutes,
                actualMinutes: day.actualMinutes,
                status: day.status,
                isToday: day.dateKey == today,
                isPast: day.dateKey < today)
        }

        self.weeks = stride(from: 0, to: mapped.count, by: 7).map { offset in
            let slice = Array(mapped[offset..<min(offset + 7, mapped.count)])
            return Week(id: offset / 7, title: "Week \(offset / 7 + 1)", days: slice)
        }
        self.today = mapped.first { $0.isToday }

        let allItems = mapped.flatMap(\.items)
        self.summary = Summary(
            totalItems: allItems.count,
            doneItems: allItems.filter(\.isDone).count,
            totalMinutes: allItems.reduce(0) { $0 + $1.estimatedMinutes },
            horizonDays: mapped.count,
            missedDays: mapped.filter { $0.isPast && $0.status == .missed }.count)
    }

    // MARK: - Formatting

    static func date(from key: DateKey, calendar: Calendar) -> Date? {
        let value = Int(key.value)
        var components = DateComponents()
        components.year = value / 10_000
        components.month = (value / 100) % 100
        components.day = value % 100
        return calendar.date(from: components)
    }

    private static func label(for key: DateKey, calendar: Calendar) -> String {
        guard let date = date(from: key, calendar: calendar) else { return "\(key.value)" }
        return date.formatted(.dateTime.day().month(.abbreviated))
    }

    private static func weekday(for key: DateKey, calendar: Calendar) -> String {
        guard let date = date(from: key, calendar: calendar) else { return "" }
        return date.formatted(.dateTime.weekday(.abbreviated))
    }
}
