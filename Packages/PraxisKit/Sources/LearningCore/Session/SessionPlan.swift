import Foundation

/// A session, decided before it starts. `UF-04`.
public struct SessionPlan: Sendable, Equatable {
    public var kind: SessionKind
    public var skillID: Int64
    public var plannedMinutes: Int
    public var segments: [PlannedSegment]
    /// Concepts this session touches, in the order they are introduced.
    public var concepts: [Int64]
    /// Why these concepts, in the user's words. Shown on Today before they commit.
    public var rationale: String

    public init(kind: SessionKind, skillID: Int64, plannedMinutes: Int,
                segments: [PlannedSegment], concepts: [Int64], rationale: String) {
        self.kind = kind; self.skillID = skillID; self.plannedMinutes = plannedMinutes
        self.segments = segments; self.concepts = concepts; self.rationale = rationale
    }

    public var estimatedMinutes: Int {
        segments.reduce(0) { $0 + $1.estimatedMinutes }
    }
    public var itemCount: Int {
        segments.reduce(0) { $0 + $1.items.count }
    }
    public var isEmpty: Bool { segments.allSatisfy { $0.items.isEmpty && $0.content == nil } }
}

public enum SessionKind: String, CaseIterable, Sendable {
    case study, review, drill, interview, diagnostic, freeform
}

public struct PlannedSegment: Sendable, Equatable, Identifiable {
    public var id: Int { sortOrder }
    public var kind: SegmentKind
    public var sortOrder: Int
    public var conceptID: Int64?
    public var estimatedMinutes: Int
    public var items: [PlannedItem]
    /// For `learn` and `example`, which carry prose rather than items. Generated lazily —
    /// `nil` here means "not fetched yet", not "empty".
    public var content: String?

    public init(kind: SegmentKind, sortOrder: Int, conceptID: Int64? = nil,
                estimatedMinutes: Int, items: [PlannedItem] = [], content: String? = nil) {
        self.kind = kind; self.sortOrder = sortOrder; self.conceptID = conceptID
        self.estimatedMinutes = estimatedMinutes; self.items = items; self.content = content
    }
}

/// `FR-SES-01`.
public enum SegmentKind: String, CaseIterable, Sendable {
    case learn, example, practice, quiz, code, flashcard, recap

    /// Whether the segment draws from the item pool.
    public var usesItems: Bool {
        switch self {
        case .practice, .quiz, .code, .flashcard: true
        case .learn, .example, .recap: false
        }
    }
}

/// An item slot in the plan — what to ask about and how hard, resolved to a real `Item` when
/// the segment begins.
///
/// Planning deliberately does not bind to item ids. The pool may be topped up by a
/// background generation between planning and reaching the segment, and a plan that pinned
/// ids would ignore anything that arrived in the meantime.
public struct PlannedItem: Sendable, Equatable, Identifiable {
    public var id: Int { position }
    public var conceptID: Int64
    public var band: DifficultyBand
    /// Target Elo, from the learner's θ and the desired success rate. Finer-grained than the
    /// band and what pool selection actually sorts on.
    public var targetRating: Double
    public var purpose: Purpose
    public var position: Int

    public enum Purpose: String, Sendable, Equatable {
        /// Scheduled retrieval of something already learned.
        case review
        /// Consolidation of a concept in progress.
        case practice
        /// First contact.
        case fresh
    }

    public init(conceptID: Int64, band: DifficultyBand, targetRating: Double,
                purpose: Purpose, position: Int = 0) {
        self.conceptID = conceptID; self.band = band; self.targetRating = targetRating
        self.purpose = purpose; self.position = position
    }
}
