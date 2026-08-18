import Foundation

/// The fixed top-level taxonomy (`FR-MIS-02`).
///
/// **Closed on purpose, and small on purpose.** A taxonomy the user cannot hold in their head
/// is one they cannot disagree with, and `FR-MIS-08` makes disagreement the whole point — the
/// learner's reclassification is permanent and outranks the model's. Free-text nuance goes in
/// `subtype`, where being wrong costs nothing.
public enum MistakeCategory: String, Sendable, Equatable, CaseIterable, Codable {
    /// The idea itself is wrong or missing.
    case conceptual
    /// The idea is right, the execution is not — an off-by-one, a wrong step order.
    case procedural
    /// Knew it, and slipped anyway.
    case careless
    /// Could not retrieve it in time, but recognises it once seen.
    case recall
    /// Ran out of time rather than out of understanding.
    case timeManagement = "time_management"
    /// Answered a different question from the one asked.
    case misread
    /// Confident and wrong — the most costly kind, because it does not prompt review.
    case overconfidence

    /// What the learner is told this means. Plain, and never a diagnosis of *them*.
    ///
    /// `FR-LMD-06` forbids surfacing inferences about the person as statements of fact.
    /// These describe the *answer*, not the answerer: "this was a slip" rather than
    /// "you are careless".
    /// The taxonomy word, for a legend or a filter. `label` is the learner-facing phrasing;
    /// this is the name of the category itself, with the underscore that only the database
    /// needs taken out — `time_management` is a column value, not something to show anyone.
    public var displayName: String {
        rawValue.replacingOccurrences(of: "_", with: " ")
    }

    public var label: String {
        switch self {
        case .conceptual: "the idea underneath"
        case .procedural: "a step went wrong"
        case .careless: "a slip"
        case .recall: "couldn't retrieve it"
        case .timeManagement: "ran out of time"
        case .misread: "answered a different question"
        case .overconfidence: "sure, and wrong"
        }
    }

    /// Whether the fix is teaching or practice. Drives `RemediationPolicy`.
    ///
    /// The distinction that matters: a conceptual gap does not close by doing more of the
    /// same questions, and a procedural slip does not close by re-reading the explanation.
    public var needsReteaching: Bool {
        switch self {
        case .conceptual, .misread: true
        case .procedural, .careless, .recall, .timeManagement, .overconfidence: false
        }
    }
}

/// One recorded mistake (`FR-MIS-01`, `FR-MIS-03`).
public struct Mistake: Sendable, Equatable, Identifiable {
    public var id: Int64
    public var uuid: UUID
    public var attemptID: Int64
    public var conceptID: Int64?
    public var skillID: Int64?
    public var category: MistakeCategory
    /// Free text from the classifier — "confused O(n log n) with O(n)".
    public var subtype: String?
    public var summary: String
    /// Why it likely happened.
    public var why: String?
    /// What to do differently.
    public var fix: String?
    /// 1–3. Only ever set by the classifier or the user, never inferred from score.
    public var severity: Int
    public var classifiedBy: String?
    /// `FR-MIS-08`: sticky. Once the learner has ruled, no model overwrites it.
    public var userOverride: Bool
    public var patternID: Int64?
    public var dismissedAt: Timestamp?
    public var createdAt: Timestamp

    /// `id` and `uuid` are supplied, never defaulted: `UUID()` is randomness, and
    /// `LearningCore` is deterministic by rule (`Tools/check-deps.swift`). Persistence mints
    /// both.
    public init(id: Int64, uuid: UUID, attemptID: Int64,
                conceptID: Int64? = nil, skillID: Int64? = nil,
                category: MistakeCategory, subtype: String? = nil, summary: String,
                why: String? = nil, fix: String? = nil, severity: Int = 2,
                classifiedBy: String? = nil, userOverride: Bool = false,
                patternID: Int64? = nil, dismissedAt: Timestamp? = nil,
                createdAt: Timestamp = Timestamp(millis: 0)) {
        self.id = id; self.uuid = uuid; self.attemptID = attemptID
        self.conceptID = conceptID; self.skillID = skillID
        self.category = category; self.subtype = subtype; self.summary = summary
        self.why = why; self.fix = fix; self.severity = min(max(severity, 1), 3)
        self.classifiedBy = classifiedBy; self.userOverride = userOverride
        self.patternID = patternID; self.dismissedAt = dismissedAt
        self.createdAt = createdAt
    }

    public var isDismissed: Bool { dismissedAt != nil }
}

/// A recurring mistake, clustered from several (`FR-MIS-04`, `FR-MIS-05`).
public struct MistakePattern: Sendable, Equatable, Identifiable {
    public var id: Int64
    public var uuid: UUID
    public var skillID: Int64?
    public var label: String
    public var description: String?
    public var category: MistakeCategory
    public var occurrences: Int
    public var firstSeenAt: Timestamp
    public var lastSeenAt: Timestamp
    public var trend: Trend
    /// How many occurrences the trend was computed from. Displayed with it, always
    /// (`FR-MIS-05`) — a trend without its sample size is a number pretending to be a fact.
    public var trendSampleSize: Int
    public var resolvedAt: Timestamp?

    public init(id: Int64, uuid: UUID, skillID: Int64? = nil, label: String,
                description: String? = nil, category: MistakeCategory, occurrences: Int = 0,
                firstSeenAt: Timestamp, lastSeenAt: Timestamp, trend: Trend = .unknown,
                trendSampleSize: Int = 0, resolvedAt: Timestamp? = nil) {
        self.id = id; self.uuid = uuid; self.skillID = skillID
        self.label = label; self.description = description; self.category = category
        self.occurrences = occurrences
        self.firstSeenAt = firstSeenAt; self.lastSeenAt = lastSeenAt
        self.trend = trend; self.trendSampleSize = trendSampleSize
        self.resolvedAt = resolvedAt
    }

    public enum Trend: String, Sendable, Equatable, CaseIterable, Codable {
        case unknown, improving, flat, worsening

        /// What the UI shows. `unknown` is stated as a lack of data, not as stability —
        /// `FR-MIS-06` exists because "flat" reads as a finding and "not enough data yet"
        /// does not.
        public var label: String {
            switch self {
            case .unknown: "not enough data yet"
            case .improving: "improving"
            case .flat: "flat"
            case .worsening: "worsening"
            }
        }
    }

    public var isResolved: Bool { resolvedAt != nil }
}
