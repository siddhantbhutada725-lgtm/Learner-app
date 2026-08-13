import Foundation

/// A question, exercise, or task. `docs/04-data-model.md §4.5`.
public struct Item: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var uuid: UUID
    public var skillID: Int64?
    public var kind: ItemKind
    public var difficulty: DifficultyBand
    /// Empirical difficulty on the Elo scale. Seeded from `difficulty.eloSeed` and corrected
    /// by every attempt — the band is the guess, this is the measurement.
    public var eloRating: Double
    public var eloN: Int

    public var prompt: String
    /// Reference answer or solution. Hidden until graded.
    public var answer: String?
    public var explanation: String?
    public var language: String?
    public var starterCode: String?
    public var timeLimitSeconds: Int?

    public var origin: Origin
    public var modelID: String?
    public var promptVersion: String?
    /// Idempotency key for generation (`FR-ITM-10`). A retry with the same seed must not
    /// produce a second copy of the same item.
    public var generationSeed: String?

    public var verification: VerificationStatus
    public var timesShown: Int
    public var lastShownAt: Timestamp?
    /// Dedup across generations, independent of the seed — two runs that happen to produce
    /// identical text are the same item however they were asked for.
    public var contentHash: String

    public init(id: Int64, uuid: UUID, skillID: Int64? = nil, kind: ItemKind = .mcq,
                difficulty: DifficultyBand = .medium, eloRating: Double? = nil, eloN: Int = 0,
                prompt: String, answer: String? = nil, explanation: String? = nil,
                language: String? = nil, starterCode: String? = nil,
                timeLimitSeconds: Int? = nil, origin: Origin = .ai, modelID: String? = nil,
                promptVersion: String? = nil, generationSeed: String? = nil,
                verification: VerificationStatus = .unverified, timesShown: Int = 0,
                lastShownAt: Timestamp? = nil, contentHash: String = "") {
        self.id = id; self.uuid = uuid; self.skillID = skillID; self.kind = kind
        self.difficulty = difficulty
        self.eloRating = eloRating ?? difficulty.eloSeed
        self.eloN = eloN
        self.prompt = prompt; self.answer = answer; self.explanation = explanation
        self.language = language; self.starterCode = starterCode
        self.timeLimitSeconds = timeLimitSeconds
        self.origin = origin; self.modelID = modelID; self.promptVersion = promptVersion
        self.generationSeed = generationSeed
        self.verification = verification; self.timesShown = timesShown
        self.lastShownAt = lastShownAt; self.contentHash = contentHash
    }

    /// `FR-ITM-05`. Practising an unverified item is fine — believing what it implies about
    /// your ability is not.
    public var contributesToMastery: Bool { verification.contributesToMastery }

    /// Whether grading needs a model, or can be settled locally and instantly.
    public var needsAIGrading: Bool { kind.gradingMethod == .rubricAI }
}

/// `FR-ITM-01`.
public enum ItemKind: String, CaseIterable, Sendable {
    case mcq
    case multiSelect = "multi_select"
    case shortAnswer = "short_answer"
    case longAnswer = "long_answer"
    case coding
    case debugging
    case systemDesign = "system_design"
    case practicalTask = "practical_task"
    case interview

    /// How an answer to this kind is scored.
    public var gradingMethod: GradingMethod {
        switch self {
        case .mcq, .multiSelect: .exact
        case .coding, .debugging: .testRun
        case .shortAnswer, .longAnswer, .systemDesign, .interview: .rubricAI
        case .practicalTask: .selfReported
        }
    }

    /// Coding kinds must carry a reference solution and tests (`FR-ITM-06`).
    public var requiresTests: Bool { self == .coding || self == .debugging }

    public var isMultipleChoice: Bool { self == .mcq || self == .multiSelect }
}

public enum GradingMethod: String, CaseIterable, Sendable {
    case exact
    case testRun = "test_run"
    case rubricAI = "rubric_ai"
    /// The learner marks their own work. Honest for open-ended practical tasks, and
    /// deliberately never contributes to mastery on its own.
    case selfReported = "self"
}

/// How much an item has been checked (`FR-ITM-04`).
///
/// Ordered, and the order is load-bearing: `FR-ITM-05` gates mastery on
/// `>= cross_model`, which is why this is `Comparable` rather than a bag of cases.
public enum VerificationStatus: String, CaseIterable, Sendable, Comparable {
    /// Generated and never checked. Practisable, badged, and it must not move mastery.
    case unverified
    /// The same model agreed with itself on a second pass. Weak evidence — it rules out
    /// slips, not misconceptions.
    case selfConsistent = "self_consistent"
    /// A different model agreed. The floor for affecting mastery.
    case crossModel = "cross_model"
    /// The reference solution passed its own tests in the sandbox. The only tier that is
    /// not another opinion (`docs/17 § W7`).
    case executed
    /// The user vouched for it, which outranks any automated check.
    case userConfirmed = "user_confirmed"
    /// Known bad. Kept rather than deleted so generation quality stays measurable.
    case rejected

    /// Deliberately not `allCases.firstIndex` — `rejected` sorts *below* everything despite
    /// coming last in the case list, and a derived ordering would silently rank it highest.
    private var rank: Int {
        switch self {
        case .rejected: -1
        case .unverified: 0
        case .selfConsistent: 1
        case .crossModel: 2
        case .executed: 3
        case .userConfirmed: 4
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }

    /// `FR-ITM-05`.
    public var contributesToMastery: Bool { self >= .crossModel }

    /// Shown next to the item when it hasn't been checked.
    public var badge: String? {
        switch self {
        case .unverified: "unverified — practise freely, but this won't affect your mastery"
        case .selfConsistent: "lightly checked — one model, twice"
        case .rejected: "this item was rejected"
        case .crossModel, .executed, .userConfirmed: nil
        }
    }
}

public struct ItemOption: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var sortOrder: Int
    public var body: String
    public var isCorrect: Bool
    /// Why this distractor is tempting. Shown after answering — the wrong option is only
    /// instructive if the learner finds out what it was testing.
    public var rationale: String?

    public init(id: Int64 = 0, sortOrder: Int, body: String, isCorrect: Bool = false,
                rationale: String? = nil) {
        self.id = id; self.sortOrder = sortOrder; self.body = body
        self.isCorrect = isCorrect; self.rationale = rationale
    }
}

/// One executable check for a coding item (`FR-ITM-06`).
public struct ItemTest: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var sortOrder: Int
    public var input: String
    public var expected: String
    /// Hidden tests run but are not shown before submission, so a solution cannot be
    /// written to the visible cases alone.
    public var isHidden: Bool
    public var timeoutMS: Int

    public init(id: Int64 = 0, sortOrder: Int, input: String, expected: String,
                isHidden: Bool = false, timeoutMS: Int = 2000) {
        self.id = id; self.sortOrder = sortOrder; self.input = input
        self.expected = expected; self.isHidden = isHidden; self.timeoutMS = timeoutMS
    }
}

/// One graded response.
public struct Attempt: Identifiable, Hashable, Sendable {
    public let id: Int64
    public var uuid: UUID
    public var itemID: Int64
    public var sessionID: Int64?
    public var startedAt: Timestamp
    public var submittedAt: Timestamp
    public var latencyMS: Int
    public var responseText: String?
    /// `nil` until graded — free-text answers advance the UI optimistically and are scored
    /// afterwards, so "not yet graded" and "wrong" must stay distinguishable.
    public var isCorrect: Bool?
    public var score: Double?
    public var gradingMethod: GradingMethod?
    public var graderModel: String?
    public var feedback: String?
    public var confidencePre: Int?
    public var confidencePost: Int?
    public var hintsUsed: Int
    public var wasDisputed: Bool
    /// Snapshots, so the ability trace can be reconstructed without replaying every attempt.
    public var thetaBefore: Double?
    public var thetaAfter: Double?

    public init(id: Int64 = 0, uuid: UUID, itemID: Int64, sessionID: Int64? = nil,
                startedAt: Timestamp, submittedAt: Timestamp, latencyMS: Int,
                responseText: String? = nil, isCorrect: Bool? = nil, score: Double? = nil,
                gradingMethod: GradingMethod? = nil, graderModel: String? = nil,
                feedback: String? = nil, confidencePre: Int? = nil,
                confidencePost: Int? = nil, hintsUsed: Int = 0, wasDisputed: Bool = false,
                thetaBefore: Double? = nil, thetaAfter: Double? = nil) {
        self.id = id; self.uuid = uuid; self.itemID = itemID; self.sessionID = sessionID
        self.startedAt = startedAt; self.submittedAt = submittedAt; self.latencyMS = latencyMS
        self.responseText = responseText; self.isCorrect = isCorrect; self.score = score
        self.gradingMethod = gradingMethod; self.graderModel = graderModel
        self.feedback = feedback; self.confidencePre = confidencePre
        self.confidencePost = confidencePost; self.hintsUsed = hintsUsed
        self.wasDisputed = wasDisputed
        self.thetaBefore = thetaBefore; self.thetaAfter = thetaAfter
    }

    public var isGraded: Bool { score != nil }

    /// Credit after hint discounting. Applied once, here, so no call site can apply it twice
    /// (`EloRater.update` deliberately does not do this itself).
    public var effectiveScore: Double? {
        score.map { $0 * pow(0.6, Double(hintsUsed)) }
    }

    /// Fast *and* wrong on something already established is the signature of a slip rather
    /// than a misconception — the distinction `classify_mistake` exists to make in M6.
    public func wasRushed(medianLatencyMS: Int) -> Bool {
        isCorrect == false && latencyMS < medianLatencyMS / 3
    }
}
