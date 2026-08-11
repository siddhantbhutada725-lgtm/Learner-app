import Foundation

// The knowledge structure: domains hold skills, skills hold concepts, concepts form a
// prerequisite DAG. See `docs/04-data-model.md §4.2`.

public struct Domain: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var uuid: UUID
    public var name: String
    public var icon: String?
    public var colorHex: String?
    public var sortOrder: Int
    public var isBuiltIn: Bool

    public init(id: Int64, uuid: UUID, name: String, icon: String? = nil,
                colorHex: String? = nil, sortOrder: Int = 0, isBuiltIn: Bool = false) {
        self.id = id; self.uuid = uuid; self.name = name; self.icon = icon
        self.colorHex = colorHex; self.sortOrder = sortOrder; self.isBuiltIn = isBuiltIn
    }
}

public struct Skill: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var uuid: UUID
    public var domainID: Int64
    public var name: String
    public var summary: String?
    public var goal: String?
    public var targetDate: Timestamp?
    public var status: SkillStatus
    public var weeklyMinutesTarget: Int
    public var diagnosticDoneAt: Timestamp?
    public var lastStudiedAt: Timestamp?

    public init(id: Int64, uuid: UUID, domainID: Int64, name: String, summary: String? = nil,
                goal: String? = nil, targetDate: Timestamp? = nil, status: SkillStatus = .active,
                weeklyMinutesTarget: Int = 300, diagnosticDoneAt: Timestamp? = nil,
                lastStudiedAt: Timestamp? = nil) {
        self.id = id; self.uuid = uuid; self.domainID = domainID; self.name = name
        self.summary = summary; self.goal = goal; self.targetDate = targetDate
        self.status = status; self.weeklyMinutesTarget = weeklyMinutesTarget
        self.diagnosticDoneAt = diagnosticDoneAt; self.lastStudiedAt = lastStudiedAt
    }
}

public enum SkillStatus: String, CaseIterable, Sendable {
    case active, paused, completed, archived
}

public struct Concept: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var uuid: UUID
    public var skillID: Int64
    public var name: String
    public var summary: String?
    public var difficulty: DifficultyBand
    public var estimatedMinutes: Int
    /// Topological depth in the prerequisite DAG. Derived — see `ConceptGraph.depths()`.
    public var depth: Int
    public var origin: Origin
    public var userState: ConceptUserState

    public init(id: Int64, uuid: UUID, skillID: Int64, name: String, summary: String? = nil,
                difficulty: DifficultyBand = .medium, estimatedMinutes: Int = 30,
                depth: Int = 0, origin: Origin = .ai, userState: ConceptUserState = .normal) {
        self.id = id; self.uuid = uuid; self.skillID = skillID; self.name = name
        self.summary = summary; self.difficulty = difficulty
        self.estimatedMinutes = estimatedMinutes; self.depth = depth
        self.origin = origin; self.userState = userState
    }

    /// Concepts the user has excluded are still in the graph — they shape prerequisites —
    /// but they are never scheduled.
    public var isSchedulable: Bool {
        userState == .normal || userState == .focus
    }
}

public enum DifficultyBand: String, CaseIterable, Sendable, Comparable {
    case easy, medium, hard, expert

    /// Elo seed for an item of this band, before empirical correction
    /// (`docs/04-data-model.md §7`).
    public var eloSeed: Double {
        switch self {
        case .easy: 900
        case .medium: 1200
        case .hard: 1500
        case .expert: 1800
        }
    }

    private var order: Int { Self.allCases.firstIndex(of: self)! }
    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.order < rhs.order }
}

/// Who created a row. `user` origin is never overwritten by regeneration (`FR-KNW-06`).
public enum Origin: String, CaseIterable, Sendable {
    case ai, user, `import`
}

public enum ConceptUserState: String, CaseIterable, Sendable {
    case normal
    /// "I already know this" — excluded from scheduling, kept in the graph (`FR-KNW-08`).
    case known
    case notRelevant = "not_relevant"
    /// Deliberately prioritised by the user.
    case focus
}

public struct ConceptEdge: Hashable, Sendable {
    public var fromID: Int64
    public var toID: Int64
    public var kind: EdgeKind
    public var weight: Double
    public var origin: Origin

    public init(fromID: Int64, toID: Int64, kind: EdgeKind = .prerequisite,
                weight: Double = 1.0, origin: Origin = .ai) {
        self.fromID = fromID; self.toID = toID; self.kind = kind
        self.weight = weight; self.origin = origin
    }
}

public enum EdgeKind: String, CaseIterable, Sendable {
    /// `from` must be understood before `to`. **Direction matters**: the edge points from
    /// the prerequisite to the thing it unlocks, so following edges forwards moves toward
    /// more advanced material.
    case prerequisite
    /// Related but not blocking. Ignored by ordering, used for recommendations.
    case related
    /// `to` is a deeper treatment of `from`.
    case refines

    /// Only prerequisites constrain ordering and unlocking.
    public var constrainsOrder: Bool { self == .prerequisite }
}
