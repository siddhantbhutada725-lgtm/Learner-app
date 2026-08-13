import Foundation
import LearningCore

/// Everything S01 renders (`docs/05 § S01`).
///
/// The screen answers one question — *what do I do right now* — with one obvious action.
/// The failure mode of learning apps is a dashboard that makes you choose, and choosing is
/// friction, and friction is where habits die. So the model has exactly one primary action
/// and everything else is explicitly secondary.
public struct TodayScreenModel: Sendable, Equatable {

    public enum State: Sendable, Equatable {
        /// No skills yet. One card, one action.
        case firstRun
        /// A session is waiting to be picked up (`FR-SES-09`).
        case resumable(Resume)
        case ready(Primary)
        /// Nothing due and nothing weak. Says so and **does not manufacture work**.
        case allDone(nextDue: String?)
    }

    public struct Primary: Sendable, Equatable {
        public let skillID: Int64
        public let skillName: String
        public let minutes: Int
        public let headline: String
        /// Always present and always expandable. Principle 3: the reason is part of the
        /// recommendation, not a footnote to it.
        public let why: String
        public let itemCount: Int

        public init(skillID: Int64, skillName: String, minutes: Int, headline: String,
                    why: String, itemCount: Int) {
            self.skillID = skillID; self.skillName = skillName; self.minutes = minutes
            self.headline = headline; self.why = why; self.itemCount = itemCount
        }
    }

    public struct Resume: Sendable, Equatable {
        public let sessionID: Int64
        public let skillName: String
        public let itemsDone: Int
        public let itemsTotal: Int
        public let startedAgo: String
        /// How long is left before it auto-closes with partial credit.
        public let expiresIn: String

        public init(sessionID: Int64, skillName: String, itemsDone: Int, itemsTotal: Int,
                    startedAgo: String, expiresIn: String) {
            self.sessionID = sessionID; self.skillName = skillName
            self.itemsDone = itemsDone; self.itemsTotal = itemsTotal
            self.startedAgo = startedAgo; self.expiresIn = expiresIn
        }
    }

    /// Secondary cards. Deliberately a small, closed set — this is the row that turns a
    /// single obvious action into a dashboard if it is allowed to grow.
    public struct Suggestion: Sendable, Equatable, Identifiable {
        public var id: String { title }
        public let title: String
        public let detail: String
        public let actionLabel: String
        public let kind: Kind

        public enum Kind: String, Sendable, Equatable {
            case review, drill, weeklyReview, plan
        }

        public init(title: String, detail: String, actionLabel: String, kind: Kind) {
            self.title = title; self.detail = detail
            self.actionLabel = actionLabel; self.kind = kind
        }
    }

    public struct Week: Sendable, Equatable {
        public let sessionsDone: Int
        public let sessionsTarget: Int
        public let focusedMinutes: Int
        public let targetMinutes: Int
        /// Focused minutes per day, oldest first. Drives the sparkline.
        public let dailyMinutes: [Int]

        public init(sessionsDone: Int, sessionsTarget: Int, focusedMinutes: Int,
                    targetMinutes: Int, dailyMinutes: [Int]) {
            self.sessionsDone = sessionsDone; self.sessionsTarget = sessionsTarget
            self.focusedMinutes = focusedMinutes; self.targetMinutes = targetMinutes
            self.dailyMinutes = dailyMinutes
        }

        /// "4 / 5 sessions", never "80% complete" — no numbers without context.
        public var sessionsLabel: String { "\(sessionsDone) / \(sessionsTarget) sessions" }
        public var focusLabel: String {
            "\(focusedMinutes / 60)h \(focusedMinutes % 60)m / \(targetMinutes / 60)h focus"
        }
    }

    public let dateLabel: String
    public let state: State
    public let suggestions: [Suggestion]
    public let week: Week
    /// Shown as a banner when the app is degraded in a way that changes what it can do.
    public let banner: String?

    public init(dateLabel: String, state: State, suggestions: [Suggestion] = [],
                week: Week, banner: String? = nil) {
        self.dateLabel = dateLabel
        self.state = state
        self.suggestions = suggestions
        self.week = week
        self.banner = banner
    }

    /// The one action, if there is one.
    public var primary: Primary? {
        if case .ready(let primary) = state { return primary }
        return nil
    }

    public var resume: Resume? {
        if case .resumable(let resume) = state { return resume }
        return nil
    }

    // MARK: - Building

    /// Turns a plan into the primary card.
    ///
    /// A plan with no items is **not** offered as a session. Presenting a Start button that
    /// opens an empty session is worse than saying there is nothing to do — which is what
    /// `allDone` is for.
    public static func ready(plan: SessionPlan, skillName: String, dateLabel: String,
                             week: Week, suggestions: [Suggestion] = [],
                             banner: String? = nil) -> TodayScreenModel {
        guard !plan.isEmpty, plan.itemCount > 0 else {
            return TodayScreenModel(dateLabel: dateLabel, state: .allDone(nextDue: nil),
                                    suggestions: suggestions, week: week, banner: banner)
        }

        let conceptCount = plan.concepts.count
        let headline = conceptCount == 1
            ? skillName
            : "\(skillName) · \(conceptCount) concepts"

        return TodayScreenModel(
            dateLabel: dateLabel,
            state: .ready(Primary(
                skillID: plan.skillID, skillName: skillName,
                minutes: plan.plannedMinutes, headline: headline,
                why: plan.rationale, itemCount: plan.itemCount)),
            suggestions: suggestions, week: week, banner: banner)
    }
}
