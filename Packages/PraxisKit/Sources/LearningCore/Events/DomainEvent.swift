import Foundation

/// The kind of a journal entry.
///
/// Deliberately a string wrapper rather than an `enum`: the `event` table is append-only and
/// must stay readable for years. A closed enum would fail to decode a row written by a newer
/// build, which is exactly the failure the journal exists to avoid.
public struct EventKind: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    // Lifecycle
    public static let profileCreated       = EventKind(rawValue: "profile_created")
    public static let providerConfigured   = EventKind(rawValue: "provider_configured")

    // Knowledge
    public static let skillCreated         = EventKind(rawValue: "skill_created")
    public static let graphGenerated       = EventKind(rawValue: "graph_generated")
    public static let graphEdited          = EventKind(rawValue: "graph_edited")

    // Diagnostic
    public static let diagnosticStarted    = EventKind(rawValue: "diagnostic_started")
    public static let diagnosticCompleted  = EventKind(rawValue: "diagnostic_completed")
    public static let placementApplied     = EventKind(rawValue: "placement_applied")
    public static let placementOverridden  = EventKind(rawValue: "placement_overridden")

    // Planning
    public static let roadmapGenerated     = EventKind(rawValue: "roadmap_generated")
    public static let planItemCompleted    = EventKind(rawValue: "plan_item_completed")

    // Sessions
    public static let sessionStarted       = EventKind(rawValue: "session_started")
    public static let sessionPaused        = EventKind(rawValue: "session_paused")
    public static let sessionResumed       = EventKind(rawValue: "session_resumed")
    public static let sessionEnded         = EventKind(rawValue: "session_ended")
    public static let segmentStarted       = EventKind(rawValue: "segment_started")

    // Practice
    public static let itemAttempted        = EventKind(rawValue: "item_attempted")
    public static let mistakeLogged        = EventKind(rawValue: "mistake_logged")
    public static let cardCreated          = EventKind(rawValue: "card_created")
    public static let cardReviewed         = EventKind(rawValue: "card_reviewed")

    // Operations
    public static let backupCreated        = EventKind(rawValue: "backup_created")
    public static let actionUndone         = EventKind(rawValue: "action_undone")
    public static let actionRedone         = EventKind(rawValue: "action_redone")
    public static let corruptionDetected   = EventKind(rawValue: "corruption_detected")
    public static let recoveryPerformed    = EventKind(rawValue: "recovery_performed")
}

/// One immutable entry in the append-only journal.
///
/// The journal is the source of truth for everything analytic. Domain tables hold current
/// state; this holds history. Any metric can be recomputed from it, including metrics that
/// don't exist yet — see `docs/03-architecture.md §6` and ADR-009.
public struct DomainEvent: Sendable, Equatable {
    public var at: Timestamp
    public var kind: EventKind
    public var skillID: Int64?
    public var conceptID: Int64?
    public var sessionID: Int64?
    public var itemID: Int64?
    public var cardID: Int64?
    public var payload: [String: JSONValue]
    public var schemaVersion: Int

    public init(
        at: Timestamp,
        kind: EventKind,
        skillID: Int64? = nil,
        conceptID: Int64? = nil,
        sessionID: Int64? = nil,
        itemID: Int64? = nil,
        cardID: Int64? = nil,
        payload: [String: JSONValue] = [:],
        schemaVersion: Int = 1
    ) {
        self.at = at
        self.kind = kind
        self.skillID = skillID
        self.conceptID = conceptID
        self.sessionID = sessionID
        self.itemID = itemID
        self.cardID = cardID
        self.payload = payload
        self.schemaVersion = schemaVersion
    }
}

/// Implemented by `Persistence`.
///
/// `append` is `async` but deliberately not `throws`: losing an analytics event is
/// acceptable, failing a user's session because the journal write failed is not. Failures
/// are logged and dropped.
public protocol EventJournal: Sendable {
    func append(_ event: DomainEvent) async
    func append(_ events: [DomainEvent]) async
    func query(kinds: [EventKind], from: Timestamp, to: Timestamp) async throws -> [DomainEvent]
}
