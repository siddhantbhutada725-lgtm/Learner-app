import Foundation
import LearningCore

/// The swap point.
///
/// Adding a provider is one conformance and one row in the model table — no feature code
/// changes (`FR-AIO-04`). Models will get better and cheaper every year and this is the
/// seam that lets them be replaced without touching pedagogy (ADR-015).
public protocol ModelProvider: Sendable {
    var kind: ProviderKind { get }
    var isLocal: Bool { get }

    /// What this provider can currently serve. Used to detect a model id that has been
    /// retired out from under us — free tiers change without notice.
    func availableModels() async throws -> [String]

    func health() async -> ProviderHealth

    func complete(_ request: CompletionRequest) async throws -> CompletionResponse

    /// Token stream for user-facing generation. Cancelling must stop consumption.
    func stream(_ request: CompletionRequest) -> AsyncThrowingStream<StreamChunk, any Error>
}

public extension ModelProvider {
    var isLocal: Bool { kind.isLocal }

    /// Providers without a native streaming path get a one-chunk stream, so callers never
    /// need to branch on capability.
    func stream(_ request: CompletionRequest) -> AsyncThrowingStream<StreamChunk, any Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    let response = try await complete(request)
                    continuation.yield(StreamChunk(text: response.text, isFinal: true,
                                                   usage: response.usage))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

public struct ChatMessage: Sendable, Equatable, Codable {
    public enum Role: String, Sendable, Codable { case system, user, assistant }
    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

public struct CompletionRequest: Sendable {
    public let model: String
    public let system: String?
    public let messages: [ChatMessage]
    /// When the provider supports native structured output it is used; otherwise the schema
    /// is described in the prompt and validated afterwards either way.
    public let jsonSchema: String?
    public let maxOutputTokens: Int
    public let temperature: Double
    public let stopSequences: [String]
    public let timeout: TimeInterval
    /// Whether a reasoning model may spend output tokens thinking before it answers.
    ///
    /// **Off by default, and that default is load-bearing.** A thinking model counts its
    /// reasoning against `maxOutputTokens`, so one given a tight budget emits a long private
    /// monologue, hits the cap, and returns *empty content* — which arrives at
    /// `OutputValidator` as "not JSON" and reads like the model is incapable of following
    /// the contract. Every capability that parses a schema wants the answer, not the
    /// reasoning; the handful that produce prose can opt in and raise the budget to match.
    public let allowsReasoning: Bool

    public init(model: String, system: String? = nil, messages: [ChatMessage],
                jsonSchema: String? = nil, maxOutputTokens: Int = 2048,
                temperature: Double = 0.7, stopSequences: [String] = [],
                timeout: TimeInterval = 120, allowsReasoning: Bool = false) {
        self.model = model; self.system = system; self.messages = messages
        self.jsonSchema = jsonSchema; self.maxOutputTokens = maxOutputTokens
        self.temperature = temperature; self.stopSequences = stopSequences
        self.timeout = timeout; self.allowsReasoning = allowsReasoning
    }

    /// Rough count for quota pre-authorisation. Deliberately an over-estimate: refusing a
    /// request that would have fit is cheap, discovering a 429 mid-stream is not.
    public var estimatedInputTokens: Int {
        let characters = (system?.count ?? 0) + messages.reduce(0) { $0 + $1.content.count }
        return Int(Double(characters) / 3.6) + 16 * messages.count
    }
}

public struct TokenUsage: Sendable, Equatable {
    public var input: Int
    public var output: Int
    public var cached: Int
    /// True when the provider didn't report counts and these are estimates.
    public var isEstimated: Bool

    public init(input: Int = 0, output: Int = 0, cached: Int = 0, isEstimated: Bool = false) {
        self.input = input; self.output = output; self.cached = cached
        self.isEstimated = isEstimated
    }

    public var total: Int { input + output }
}

public enum FinishReason: String, Sendable, Equatable {
    case stop, length, contentFilter, cancelled, other
}

public struct CompletionResponse: Sendable, Equatable {
    public let text: String
    public let usage: TokenUsage
    public let finishReason: FinishReason
    public let modelID: String

    public init(text: String, usage: TokenUsage, finishReason: FinishReason = .stop,
                modelID: String) {
        self.text = text; self.usage = usage
        self.finishReason = finishReason; self.modelID = modelID
    }
}

public struct StreamChunk: Sendable, Equatable {
    public let text: String
    public let isFinal: Bool
    public let usage: TokenUsage?

    public init(text: String, isFinal: Bool = false, usage: TokenUsage? = nil) {
        self.text = text; self.isFinal = isFinal; self.usage = usage
    }
}

public struct ProviderHealth: Sendable, Equatable {
    public let isReachable: Bool
    public let latencyMS: Int?
    public let detail: String?

    public init(isReachable: Bool, latencyMS: Int? = nil, detail: String? = nil) {
        self.isReachable = isReachable; self.latencyMS = latencyMS; self.detail = detail
    }

    public static let unreachable = ProviderHealth(isReachable: false)
}

/// What a provider can go wrong with.
///
/// `rateLimited` is separated from the rest because it is a **routing signal**, not a
/// failure: the request was well-formed and the answer is "not now" (`docs/10 § 5`).
public enum ProviderError: Error, Equatable, Sendable {
    case unreachable(String)
    case rateLimited(retryAfter: TimeInterval?)
    case unauthorized
    /// Our bug or the user's config. Never retried — retrying burns quota without changing
    /// the outcome.
    case badRequest(String)
    case modelNotFound(String)
    case timeout
    case serverError(status: Int)
    case cancelled
    case malformedResponse(String)
    /// The model used its whole output budget without producing any content.
    ///
    /// The signature failure of a reasoning model on a tight `maxOutputTokens`. Named
    /// because the alternative — an empty string reaching the validator as "not JSON" —
    /// looks exactly like a model that cannot follow the output contract, and sends you
    /// rewriting a prompt that was never the problem.
    case outputBudgetExhausted

    /// Whether trying the same model again could plausibly succeed.
    public var isRetryable: Bool {
        switch self {
        case .timeout, .serverError, .unreachable: true
        case .rateLimited: false          // handled by the quota ledger, not by retrying
        case .unauthorized, .badRequest, .modelNotFound, .cancelled, .malformedResponse,
             .outputBudgetExhausted: false
        }
    }

    /// Whether the router should try a different model.
    public var shouldFallOver: Bool {
        switch self {
        case .cancelled, .badRequest: false
        default: true
        }
    }
}
