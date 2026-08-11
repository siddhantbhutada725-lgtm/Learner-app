import Foundation
import LearningCore

/// A named unit of AI work.
///
/// The set is **closed and hand-written** (ADR-014). There is no dynamic tool registry and
/// no agent loop, which is a security posture as much as a design one: the worst case for a
/// prompt injection arriving through a retrieved document is a bad paragraph, never an
/// action.
///
/// Adding one is a deliberate act — a descriptor here, a routing entry, a prompt file, and
/// an eval set. That friction is the feature.
public struct CapabilityID: RawRepresentable, Hashable, Sendable, Codable, CustomStringConvertible {
    public let rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }
    public var description: String { rawValue }

    // Unlimited tiers
    public static let embed              = CapabilityID(rawValue: "embed")
    public static let classifyMistake    = CapabilityID(rawValue: "classify_mistake")
    public static let tagConcepts        = CapabilityID(rawValue: "tag_concepts")
    public static let summarizeDocument  = CapabilityID(rawValue: "summarize_document")
    public static let generateCards      = CapabilityID(rawValue: "generate_cards")
    public static let studyPartnerTurn   = CapabilityID(rawValue: "study_partner_turn")
    public static let gradeFreeText      = CapabilityID(rawValue: "grade_free_text")
    public static let weeklyNarrative    = CapabilityID(rawValue: "weekly_narrative")
    public static let diagnoseBottleneck = CapabilityID(rawValue: "diagnose_bottleneck")

    // Quota-consuming
    public static let generateItems        = CapabilityID(rawValue: "generate_items")
    public static let verifyItem           = CapabilityID(rawValue: "verify_item")
    public static let tutorTurn            = CapabilityID(rawValue: "tutor_turn")
    public static let explainDifferently   = CapabilityID(rawValue: "explain_differently")
    public static let interviewTurn        = CapabilityID(rawValue: "interview_turn")
    public static let generateConceptGraph = CapabilityID(rawValue: "generate_concept_graph")
    public static let generateRoadmap      = CapabilityID(rawValue: "generate_roadmap")
}

/// Where work can run. There is no T3 — no free frontier tier exists (ADR-021).
public enum ModelTier: Int, Comparable, Sendable, Codable, CaseIterable {
    /// On-device, non-LLM: Core ML embeddings, `NaturalLanguage`, deterministic Swift.
    case onDevice = 0
    /// Local LLM via Ollama / LM Studio. Unlimited and private.
    case local = 1
    /// Free-tier cloud. Rate-limited, and not private — see `DataClass`.
    case freeCloud = 2

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }

    /// T0 and T1 have no quota and never leave the machine. That asymmetry drives routing.
    public var isUnlimited: Bool { self <= .local }
    public var isLocal: Bool { self <= .local }
}

/// What a request would carry off the machine.
///
/// Attached to every request and enforced in the transport layer, not at call sites — the
/// point is that a year from now, code written by someone who has forgotten this rule still
/// cannot violate it (`docs/14-security.md §4`).
public enum DataClass: String, Hashable, Sendable, Codable, CaseIterable {
    case learnerModel   = "learner_model"
    case studyContent   = "study_content"
    case libraryPublic  = "library_public"
    /// Documents the user marked Private. **Never leaves the device, under any
    /// configuration.** This is the one class with no escape hatch.
    case libraryPrivate = "library_private"
    case userText       = "user_text"

    public var requiresLocalOnly: Bool { self == .libraryPrivate }
}

public enum CachePolicy: Sendable, Equatable {
    case none
    case ttl(seconds: Int)
    /// Content-addressed: the same input can never produce a different answer worth paying
    /// for twice.
    case permanent

    public static let thirtyDays = CachePolicy.ttl(seconds: 30 * 86_400)
    public static let ninetyDays = CachePolicy.ttl(seconds: 90 * 86_400)
    public static let sevenDays  = CachePolicy.ttl(seconds: 7 * 86_400)
    public static let oneDay     = CachePolicy.ttl(seconds: 86_400)
}

/// What happens when the preferred tier is unavailable — offline, quota spent, or the model
/// is gone. **Every capability must declare one**; a capability with no defined bottom rung
/// would fail silently, which is the thing the whole degradation ladder exists to prevent
/// (`docs/10-model-routing.md §6`).
public enum DegradedBehaviour: Sendable, Equatable {
    /// Fall back down the tiers and keep working, flagged as reduced quality.
    case degradeQuality
    /// Produce a non-AI result instead (algorithmic ordering, retrieval-only, heuristics).
    case computeLocally
    /// Hold the work until conditions allow. The user is told it is queued, never left
    /// watching a spinner.
    case defer_
    /// Honestly unavailable. Stated plainly rather than pretended around.
    case unavailable
}

/// The routing-table row for a capability.
public struct CapabilityDescriptor: Sendable, Identifiable {
    public let id: CapabilityID
    public let preferredTier: ModelTier
    /// The lowest tier that can still produce something useful.
    public let floorTier: ModelTier
    public let cachePolicy: CachePolicy
    public let dataClasses: Set<DataClass>
    public let whenDegraded: DegradedBehaviour
    /// Lower runs first when quota is contended (`docs/10 § 4`).
    public let quotaPriority: Int
    public let promptTemplate: String?

    public init(id: CapabilityID, preferredTier: ModelTier, floorTier: ModelTier,
                cachePolicy: CachePolicy = .none, dataClasses: Set<DataClass> = [.studyContent],
                whenDegraded: DegradedBehaviour = .degradeQuality,
                quotaPriority: Int = 50, promptTemplate: String? = nil) {
        self.id = id
        self.preferredTier = preferredTier
        self.floorTier = floorTier
        self.cachePolicy = cachePolicy
        self.dataClasses = dataClasses
        self.whenDegraded = whenDegraded
        self.quotaPriority = quotaPriority
        self.promptTemplate = promptTemplate
    }

    /// True when this capability would consume free-tier requests.
    public var consumesQuota: Bool { preferredTier == .freeCloud }
}

/// The authoritative routing table (`docs/10-model-routing.md §4`).
public enum CapabilityRegistry {

    public static let all: [CapabilityDescriptor] = [
        // ── Unlimited: local or on-device ────────────────────────────────────────────
        .init(id: .embed, preferredTier: .onDevice, floorTier: .onDevice,
              cachePolicy: .permanent, dataClasses: [],
              whenDegraded: .unavailable, quotaPriority: 10),

        .init(id: .diagnoseBottleneck, preferredTier: .onDevice, floorTier: .onDevice,
              cachePolicy: .oneDay, dataClasses: [.studyContent],
              // The ranking is already a pure graph computation; only the prose needs a
              // model, and losing prose costs polish, not correctness.
              whenDegraded: .computeLocally, quotaPriority: 60),

        .init(id: .classifyMistake, preferredTier: .local, floorTier: .onDevice,
              cachePolicy: .thirtyDays, dataClasses: [.studyContent, .userText],
              whenDegraded: .computeLocally, quotaPriority: 50,
              promptTemplate: "classify_mistake"),

        .init(id: .tagConcepts, preferredTier: .local, floorTier: .local,
              cachePolicy: .thirtyDays, dataClasses: [.libraryPublic],
              whenDegraded: .defer_, quotaPriority: 70, promptTemplate: "tag_concepts"),

        .init(id: .summarizeDocument, preferredTier: .local, floorTier: .local,
              cachePolicy: .permanent, dataClasses: [.libraryPublic],
              whenDegraded: .defer_, quotaPriority: 70, promptTemplate: "summarize_document"),

        .init(id: .generateCards, preferredTier: .local, floorTier: .local,
              dataClasses: [.studyContent], whenDegraded: .defer_, quotaPriority: 55,
              promptTemplate: "generate_cards"),

        .init(id: .studyPartnerTurn, preferredTier: .local, floorTier: .local,
              dataClasses: [.studyContent, .userText, .learnerModel],
              // Deliberately never escalates: this is the high-volume, low-stakes mode, and
              // it being free is what makes it get used.
              whenDegraded: .unavailable, quotaPriority: 90,
              promptTemplate: "study_partner_turn"),

        .init(id: .gradeFreeText, preferredTier: .local, floorTier: .local,
              dataClasses: [.studyContent, .userText],
              whenDegraded: .degradeQuality, quotaPriority: 40,
              promptTemplate: "grade_free_text"),

        .init(id: .weeklyNarrative, preferredTier: .local, floorTier: .local,
              cachePolicy: .permanent, dataClasses: [.studyContent, .learnerModel],
              // The numbers are computed in Swift; the model only writes prose over a JSON
              // summary, which an 8B model does adequately.
              whenDegraded: .computeLocally, quotaPriority: 80,
              promptTemplate: "weekly_narrative"),

        // ── Quota-consuming ─────────────────────────────────────────────────────────
        .init(id: .generateItems, preferredTier: .freeCloud, floorTier: .local,
              dataClasses: [.studyContent, .learnerModel],
              whenDegraded: .degradeQuality, quotaPriority: 10,
              promptTemplate: "generate_items"),

        .init(id: .verifyItem, preferredTier: .freeCloud, floorTier: .freeCloud,
              cachePolicy: .ninetyDays, dataClasses: [.studyContent],
              // Never degrades to the generator's own tier: two models from the same family
              // agreeing is not verification. Better to leave the item unverified.
              whenDegraded: .defer_, quotaPriority: 20, promptTemplate: "verify_item"),

        .init(id: .tutorTurn, preferredTier: .freeCloud, floorTier: .onDevice,
              dataClasses: [.studyContent, .learnerModel, .libraryPublic, .userText],
              whenDegraded: .degradeQuality, quotaPriority: 30, promptTemplate: "tutor_turn"),

        .init(id: .explainDifferently, preferredTier: .freeCloud, floorTier: .local,
              dataClasses: [.studyContent, .learnerModel, .userText],
              whenDegraded: .degradeQuality, quotaPriority: 35,
              promptTemplate: "explain_differently"),

        .init(id: .interviewTurn, preferredTier: .freeCloud, floorTier: .local,
              dataClasses: [.studyContent, .userText],
              whenDegraded: .degradeQuality, quotaPriority: 45,
              promptTemplate: "interview_turn"),

        .init(id: .generateConceptGraph, preferredTier: .freeCloud, floorTier: .local,
              cachePolicy: .sevenDays, dataClasses: [.studyContent],
              // The one capability that genuinely wanted a frontier model. Falls back to
              // the 12 seed graphs and manual authoring; expect to edit what it produces.
              whenDegraded: .computeLocally, quotaPriority: 25,
              promptTemplate: "generate_concept_graph"),

        .init(id: .generateRoadmap, preferredTier: .freeCloud, floorTier: .onDevice,
              cachePolicy: .sevenDays, dataClasses: [.studyContent, .learnerModel],
              // Ordering concepts is a graph problem the app already solves.
              whenDegraded: .computeLocally, quotaPriority: 40,
              promptTemplate: "generate_roadmap"),
    ]

    private static let index: [CapabilityID: CapabilityDescriptor] =
        Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })

    public static func descriptor(_ id: CapabilityID) -> CapabilityDescriptor? { index[id] }

    /// Capabilities that would consume free-tier requests, in the order they get it.
    public static var quotaConsuming: [CapabilityDescriptor] {
        all.filter(\.consumesQuota).sorted { $0.quotaPriority < $1.quotaPriority }
    }
}
