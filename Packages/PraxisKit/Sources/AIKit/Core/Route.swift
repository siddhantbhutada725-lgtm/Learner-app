import Foundation
import LearningCore

public enum ProviderKind: String, Hashable, Sendable, Codable, CaseIterable {
    case ollama, lmstudio, gemini
    case openAICompatible = "openai_compatible"
    case anthropic, coreml

    public var isLocal: Bool {
        switch self {
        case .ollama, .lmstudio, .coreml: true
        case .gemini, .openAICompatible, .anthropic: false
        }
    }
}

/// A model the router can dispatch to.
public struct ModelDescriptor: Hashable, Sendable, Identifiable {
    public let id: Int64
    public let providerID: Int64
    public let providerKind: ProviderKind
    public let modelID: String
    public let tier: ModelTier
    public let contextTokens: Int
    public let maxOutputTokens: Int
    public let inputCostPerMTok: Double
    public let outputCostPerMTok: Double
    public let supportsJSONSchema: Bool
    public let isEnabled: Bool
    /// Whether the provider may train on what is sent. The real price of a free tier.
    public let trainsOnData: Bool

    public let requestsPerMinute: Int?
    public let requestsPerDay: Int?
    public let tokensPerDay: Int?

    public init(id: Int64, providerID: Int64, providerKind: ProviderKind, modelID: String,
                tier: ModelTier, contextTokens: Int = 8192, maxOutputTokens: Int = 4096,
                inputCostPerMTok: Double = 0, outputCostPerMTok: Double = 0,
                supportsJSONSchema: Bool = false, isEnabled: Bool = true,
                trainsOnData: Bool = false, requestsPerMinute: Int? = nil,
                requestsPerDay: Int? = nil, tokensPerDay: Int? = nil) {
        self.id = id; self.providerID = providerID; self.providerKind = providerKind
        self.modelID = modelID; self.tier = tier; self.contextTokens = contextTokens
        self.maxOutputTokens = maxOutputTokens
        self.inputCostPerMTok = inputCostPerMTok; self.outputCostPerMTok = outputCostPerMTok
        self.supportsJSONSchema = supportsJSONSchema; self.isEnabled = isEnabled
        self.trainsOnData = trainsOnData
        self.requestsPerMinute = requestsPerMinute; self.requestsPerDay = requestsPerDay
        self.tokensPerDay = tokensPerDay
    }

    /// **The zero-spend predicate.** A model is free only if *both* directions are free —
    /// a model with free input and billed output is a billed model (ADR-021).
    public var isFree: Bool { inputCostPerMTok == 0 && outputCostPerMTok == 0 }

    public var isLocal: Bool { tier.isLocal }
    public var isUnlimited: Bool { requestsPerMinute == nil && requestsPerDay == nil }
}

/// Everything the router needs to choose, and everything the gates need to refuse.
public struct RoutingContext: Sendable {
    public var isOnline: Bool
    public var localServerAvailable: Bool
    public var dataClasses: Set<DataClass>
    public var estimatedInputTokens: Int
    public var latencyBudgetMS: Int?
    /// Explicit user choice, which outranks the table but never the gates.
    public var userOverride: String?
    /// Models already tried and failed this attempt.
    public var priorFailures: Set<String>
    /// Settings › AI Models › "Local-only mode". Makes the privacy question moot at a
    /// quality cost, and is available per skill as well as globally.
    public var localOnlyMode: Bool
    /// Raises the floor for this one request, above the capability's own.
    ///
    /// Set when a second opinion is the point rather than an optimisation — a disputed
    /// grade must be re-judged at a *higher* tier (`FR-ITM-08`), and re-asking the same
    /// model the same question is not a second opinion, it is the same opinion.
    ///
    /// This can only ever narrow the candidate set. It cannot reach a model the gates
    /// forbid: `DispatchGate` runs afterwards and independently, so raising a floor is
    /// never a route around the zero-spend or private-data refusals.
    public var minimumTier: ModelTier?

    public init(isOnline: Bool = true, localServerAvailable: Bool = true,
                dataClasses: Set<DataClass> = [.studyContent],
                estimatedInputTokens: Int = 1000, latencyBudgetMS: Int? = nil,
                userOverride: String? = nil, priorFailures: Set<String> = [],
                localOnlyMode: Bool = false, minimumTier: ModelTier? = nil) {
        self.isOnline = isOnline
        self.localServerAvailable = localServerAvailable
        self.dataClasses = dataClasses
        self.estimatedInputTokens = estimatedInputTokens
        self.latencyBudgetMS = latencyBudgetMS
        self.userOverride = userOverride
        self.priorFailures = priorFailures
        self.localOnlyMode = localOnlyMode
        self.minimumTier = minimumTier
    }

    /// True when nothing in this request may leave the machine.
    public var mustStayLocal: Bool {
        localOnlyMode || dataClasses.contains { $0.requiresLocalOnly }
    }
}

/// Why a request could not be dispatched.
///
/// These are outcomes, not crashes: every one has a defined response in the degradation
/// ladder, and the UI states which happened rather than showing a spinner.
public enum RoutingFailure: Error, Equatable, Sendable {
    /// A paid model was reachable in configuration but is structurally forbidden.
    case paidModelBlocked(model: String)
    /// Private data with no local model available to handle it.
    case privateDataNoLocalModel
    /// Every candidate's quota window is spent. Carries the soonest reset.
    case quotaExhausted(resetAt: Timestamp?)
    case offline
    case noModelConfigured(capability: CapabilityID)
    case unknownCapability(CapabilityID)
    /// The prompt does not fit any model this capability is allowed to use. Distinct from
    /// quota on purpose: reporting "quota exhausted" here would send the user to wait for a
    /// window that was never the problem.
    case contextTooLarge(tokens: Int, largestContext: Int)

    /// Every model that could serve this capability was already tried and failed in this
    /// dispatch.
    ///
    /// Its own case because the alternative was reporting it as `quotaExhausted`, which is
    /// what the router used to do — and with a single local model configured, *one* timeout
    /// empties the candidate list, so a slow Ollama call surfaced to the user as "free-tier
    /// quota is used up" for a model that has no quota and never leaves the machine.
    case allCandidatesFailed(models: [String])

    /// What the user is told. Never "something went wrong".
    public var userMessage: String {
        switch self {
        case .paidModelBlocked(let model):
            "\(model) costs money, and this app is configured to spend nothing."
        case .privateDataNoLocalModel:
            "This uses documents you marked Private, so it needs a local model. Start Ollama to enable it."
        case .quotaExhausted(let resetAt):
            resetAt.map { "Free-tier quota is used up. It resets \($0.date.formatted(.relative(presentation: .named)))." }
                ?? "Free-tier quota is used up for now."
        case .offline:
            "You're offline. This will run when you're back."
        case .noModelConfigured(let capability):
            "No model is configured for \(capability.rawValue)."
        case .unknownCapability(let id):
            "Unknown capability \(id.rawValue)."
        case .contextTooLarge(let tokens, let largest):
            "This is too long for the models available here — about \(tokens) tokens against a \(largest)-token limit. It needs splitting into smaller pieces."
        case .allCandidatesFailed(let models):
            models.count == 1
                ? "\(models[0]) didn't answer. If it's a local model, check Ollama is running and not still loading."
                : "None of the available models answered: \(models.joined(separator: ", "))."
        }
    }
}

/// A dispatchable decision.
public struct Route: Sendable, Equatable {
    public let model: ModelDescriptor
    public let capability: CapabilityID
    /// True when this is below the capability's preferred tier, so the UI can badge it.
    public let isDegraded: Bool

    public init(model: ModelDescriptor, capability: CapabilityID, isDegraded: Bool) {
        self.model = model
        self.capability = capability
        self.isDegraded = isDegraded
    }
}
