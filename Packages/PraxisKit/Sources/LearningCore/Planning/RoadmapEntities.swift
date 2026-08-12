import Foundation

// The planning structures: a roadmap is an ordered list of nodes, a plan is those nodes
// dealt out across calendar days. See `docs/04-data-model.md §4.3`.

public struct Roadmap: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var skillID: Int64
    public var version: Int
    public var horizonDays: Int
    /// Model id, or `nil` when this came from `RoadmapBuilder` with no model involved.
    public var generatedBy: String?
    public var promptVersion: String?
    /// Why this order. Shown to the user, and required whether a model wrote it or not.
    public var rationale: String?
    public var isCurrent: Bool
    public var createdAt: Timestamp

    public init(id: Int64, skillID: Int64, version: Int = 1, horizonDays: Int = 30,
                generatedBy: String? = nil, promptVersion: String? = nil,
                rationale: String? = nil, isCurrent: Bool = true, createdAt: Timestamp) {
        self.id = id; self.skillID = skillID; self.version = version
        self.horizonDays = horizonDays; self.generatedBy = generatedBy
        self.promptVersion = promptVersion; self.rationale = rationale
        self.isCurrent = isCurrent; self.createdAt = createdAt
    }

    /// True when nothing but arithmetic produced this — the T0 floor of `generate_roadmap`.
    public var isAlgorithmic: Bool { generatedBy == nil }
}

public struct RoadmapNode: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var conceptID: Int64?
    public var title: String
    public var kind: RoadmapNodeKind
    /// Position in the roadmap. Also the stable identity while the roadmap is unsaved:
    /// `PlanItem.nodeSortOrder` refers to this, not to `id`, so a whole plan can be built
    /// and inspected before a single row exists.
    public var sortOrder: Int
    public var estimatedMinutes: Int
    public var isMilestone: Bool
    public var status: RoadmapNodeStatus

    public init(id: Int64 = 0, conceptID: Int64? = nil, title: String,
                kind: RoadmapNodeKind, sortOrder: Int, estimatedMinutes: Int = 30,
                isMilestone: Bool = false, status: RoadmapNodeStatus = .pending) {
        self.id = id; self.conceptID = conceptID; self.title = title; self.kind = kind
        self.sortOrder = sortOrder; self.estimatedMinutes = estimatedMinutes
        self.isMilestone = isMilestone; self.status = status
    }
}

public enum RoadmapNodeKind: String, CaseIterable, Sendable {
    case learn, practice, project, assessment, review

    /// How this node appears once it is dealt onto a day. The two vocabularies differ in
    /// `docs/04 §4.3` — an `assessment` node becomes a `quiz` item — so the mapping lives
    /// here rather than being re-guessed at each call site.
    public var planItemKind: PlanItemKind {
        switch self {
        case .learn: .learn
        case .practice: .practice
        case .project: .project
        case .assessment: .quiz
        case .review: .review
        }
    }
}

public enum RoadmapNodeStatus: String, CaseIterable, Sendable {
    case pending
    case inProgress = "in_progress"
    case done, skipped
}

public struct PlanDay: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var dateKey: DateKey
    public var plannedMinutes: Int
    public var actualMinutes: Int
    public var status: PlanDayStatus
    public var items: [PlanItem]

    public init(id: Int64 = 0, dateKey: DateKey, plannedMinutes: Int = 0,
                actualMinutes: Int = 0, status: PlanDayStatus = .planned,
                items: [PlanItem] = []) {
        self.id = id; self.dateKey = dateKey; self.plannedMinutes = plannedMinutes
        self.actualMinutes = actualMinutes; self.status = status; self.items = items
    }

    public var isRest: Bool { status == .rest }
}

public enum PlanDayStatus: String, CaseIterable, Sendable {
    case planned, partial, done, missed, rest
}

public struct PlanItem: Identifiable, Hashable, Sendable {
    public let id: Int64
    /// Link to the roadmap node by its `sortOrder`. Persistence resolves this to `node_id`
    /// on write and back again on read.
    public var nodeSortOrder: Int?
    public var conceptID: Int64?
    public var kind: PlanItemKind
    public var estimatedMinutes: Int
    public var sortOrder: Int
    public var status: PlanItemStatus
    public var title: String

    public init(id: Int64 = 0, nodeSortOrder: Int? = nil, conceptID: Int64? = nil,
                kind: PlanItemKind, estimatedMinutes: Int = 20, sortOrder: Int = 0,
                status: PlanItemStatus = .pending, title: String = "") {
        self.id = id; self.nodeSortOrder = nodeSortOrder; self.conceptID = conceptID
        self.kind = kind; self.estimatedMinutes = estimatedMinutes
        self.sortOrder = sortOrder; self.status = status; self.title = title
    }
}

public enum PlanItemKind: String, CaseIterable, Sendable {
    case learn, practice, review, quiz, project, interview
}

public enum PlanItemStatus: String, CaseIterable, Sendable {
    case pending, done, skipped, deferred
}
