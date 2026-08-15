import Foundation
import GRDB
import CryptoKit
import LearningCore
import Persistence
import OSLog

/// Builds a provider from a catalogue row. A protocol so tests can inject stubs without a
/// network.
public protocol ProviderFactory: Sendable {
    func provider(for model: ModelDescriptor) throws -> any ModelProvider
}

public struct LiveProviderFactory: ProviderFactory {
    private let baseURLs: [Int64: URL]
    private let keychainAccounts: [Int64: String]

    public init(baseURLs: [Int64: URL] = [:], keychainAccounts: [Int64: String] = [:]) {
        self.baseURLs = baseURLs
        self.keychainAccounts = keychainAccounts
    }

    public func provider(for model: ModelDescriptor) throws -> any ModelProvider {
        let account = keychainAccounts[model.providerID]
        switch model.providerKind {
        case .ollama:
            return OllamaProvider(baseURL: baseURLs[model.providerID]
                                  ?? URL(string: "http://localhost:11434")!)
        case .lmstudio:
            return OpenAICompatibleProvider(
                kind: .lmstudio,
                baseURL: baseURLs[model.providerID] ?? URL(string: "http://localhost:1234")!,
                keychainAccount: nil)
        case .openAICompatible, .anthropic:
            guard let base = baseURLs[model.providerID] else {
                throw ProviderError.unreachable("no base URL configured")
            }
            return OpenAICompatibleProvider(kind: model.providerKind, baseURL: base,
                                            keychainAccount: account)
        case .gemini:
            return GeminiProvider(keychainAccount: account ?? "gemini")
        case .coreml:
            throw ProviderError.badRequest("Core ML is not an LLM provider")
        }
    }
}

/// **The choke point.**
///
/// Every outbound model request passes through here, and this is where the two refusals are
/// enforced rather than merely intended. The router already filters candidates, but that is
/// an optimisation; *this* is the guarantee. If someone bypasses the router in two years and
/// hands a `ModelDescriptor` straight to `dispatch`, the gate still fires.
///
/// It also owns everything that must happen around a call and is easy to forget: quota
/// authorisation and recording, health tracking, the response cache, and the `ai_call` log
/// that makes the egress claim in Settings verifiable rather than a promise.
public actor ProviderDispatcher {
    private let router: ModelRouter
    private let quota: QuotaLedger
    private let health: HealthCache
    private let cache: ResponseCache
    private let factory: any ProviderFactory
    private let database: AppDatabase
    private let clock: any Clock
    private let gate = DispatchGate()
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "dispatch")

    public init(router: ModelRouter, quota: QuotaLedger, health: HealthCache,
                cache: ResponseCache, factory: any ProviderFactory,
                database: AppDatabase, clock: any Clock) {
        self.router = router
        self.quota = quota
        self.health = health
        self.cache = cache
        self.factory = factory
        self.database = database
        self.clock = clock
    }

    public struct Result: Sendable {
        public let text: String
        public let modelID: String
        public let tier: ModelTier
        public let usage: TokenUsage
        public let latencyMS: Int
        public let wasCached: Bool
        /// True when this came from below the capability's preferred tier — the UI badges it.
        public let isDegraded: Bool
        /// Whether the provider that answered may train on what was sent.
        public let trainsOnData: Bool
    }

    /// Runs a capability, falling down the ladder on failure.
    ///
    /// `maxAttempts` bounds fallover, not retries against the same model: a systematic
    /// failure should not be paid for repeatedly.
    public func dispatch(capability: CapabilityID, request: CompletionRequest,
                         context: RoutingContext, jobID: Int64? = nil,
                         maxAttempts: Int = 3) async throws -> Result {
        var attemptContext = context
        attemptContext.estimatedInputTokens = request.estimatedInputTokens

        var lastError: (any Error)?

        for _ in 0..<maxAttempts {
            let route = try await router.route(capability: capability, context: attemptContext)
            let start = ContinuousClock.now

            do {
                return try await execute(route: route, capability: capability,
                                         request: request, context: attemptContext,
                                         jobID: jobID)
            } catch let error as ProviderError {
                lastError = error
                guard error.shouldFallOver else { throw error }

                if case .rateLimited(let retryAfter) = error {
                    await quota.recordRateLimit(model: route.model, retryAfter: retryAfter)
                }
                await health.recordFailure(modelID: route.model.modelID, error: error)
                // How long the failure took, not zero. A `timeout` row reading `0 ms` says
                // the request died instantly, which points at the network or a dead model —
                // and sends whoever is reading the log after entirely the wrong cause. It
                // did exactly that once.
                await logCall(route: route, capability: capability, context: attemptContext,
                              usage: TokenUsage(),
                              latencyMS: Int((ContinuousClock.now - start).inMilliseconds),
                              jobID: jobID, outcome: Self.outcome(for: error))

                attemptContext.priorFailures.insert(route.model.modelID)
            }
        }
        throw lastError ?? RoutingFailure.noModelConfigured(capability: capability)
    }

    private func execute(route: Route, capability: CapabilityID,
                         request: CompletionRequest, context: RoutingContext,
                         jobID: Int64?) async throws -> Result {
        // The guarantee. Not a re-check of what the router did — the point of putting it
        // here is that it holds for callers that never went through the router.
        try gate.authorize(model: route.model, context: context)

        let descriptor = CapabilityRegistry.descriptor(capability)
        let promptHash = Self.hash(request: request, model: route.model.modelID)

        if let policy = descriptor?.cachePolicy, policy != .none,
           let hit = await cache.get(promptHash: promptHash) {
            return Result(text: hit, modelID: route.model.modelID, tier: route.model.tier,
                          usage: TokenUsage(), latencyMS: 0, wasCached: true,
                          isDegraded: route.isDegraded, trainsOnData: route.model.trainsOnData)
        }

        try await quota.authorize(route.model, estimatedTokens: request.estimatedInputTokens)

        // **The router chose the model, so the router stamps it.** Call sites cannot know
        // which model they will get — that is the whole point of dispatching — so they leave
        // `request.model` empty and it is filled in here. Rebuilt unconditionally rather
        // than only in the schema branch: every field has to survive, and a request that
        // reaches a provider without a model name is rejected by the provider, not by us.
        let outbound = CompletionRequest(
            model: route.model.modelID,
            system: request.system,
            messages: request.messages,
            // Schema goes in the prompt instead when unsupported; the validator enforces it
            // either way.
            jsonSchema: route.model.supportsJSONSchema ? request.jsonSchema : nil,
            maxOutputTokens: request.maxOutputTokens,
            temperature: request.temperature,
            stopSequences: request.stopSequences,
            timeout: request.timeout,
            allowsReasoning: request.allowsReasoning)

        let provider = try factory.provider(for: route.model)
        let start = ContinuousClock.now
        let response = try await provider.complete(outbound)
        let latencyMS = Int((ContinuousClock.now - start).inMilliseconds)

        await quota.record(model: route.model, tokens: response.usage.total)
        await health.recordSuccess(modelID: route.model.modelID, latencyMS: latencyMS)
        await logCall(route: route, capability: capability, context: context,
                      usage: response.usage, latencyMS: latencyMS, jobID: jobID, outcome: "ok")

        if let policy = descriptor?.cachePolicy, policy != .none {
            await cache.put(promptHash: promptHash, capability: capability,
                            modelID: route.model.modelID, response: response.text,
                            policy: policy)
        }

        return Result(text: response.text, modelID: route.model.modelID,
                      tier: route.model.tier, usage: response.usage, latencyMS: latencyMS,
                      wasCached: false, isDegraded: route.isDegraded,
                      trainsOnData: route.model.trainsOnData)
    }

    /// Streamed variant for user-facing generation. Not cached — variety is the point where
    /// streaming is used, and a cached stream is just a slow paste.
    public func stream(capability: CapabilityID, request: CompletionRequest,
                       context: RoutingContext)
        async throws -> (route: Route, chunks: AsyncThrowingStream<StreamChunk, any Error>) {
        var attemptContext = context
        attemptContext.estimatedInputTokens = request.estimatedInputTokens

        let route = try await router.route(capability: capability, context: attemptContext)
        try gate.authorize(model: route.model, context: attemptContext)
        try await quota.authorize(route.model, estimatedTokens: request.estimatedInputTokens)

        let provider = try factory.provider(for: route.model)
        let model = route.model
        let quota = self.quota
        let health = self.health

        let source = provider.stream(request)
        let instrumented = AsyncThrowingStream<StreamChunk, any Error> { continuation in
            let task = Task {
                let start = ContinuousClock.now
                do {
                    for try await chunk in source {
                        continuation.yield(chunk)
                        if chunk.isFinal, let usage = chunk.usage {
                            await quota.record(model: model, tokens: usage.total)
                        }
                    }
                    await health.recordSuccess(
                        modelID: model.modelID,
                        latencyMS: Int((ContinuousClock.now - start).inMilliseconds))
                    continuation.finish()
                } catch let error as ProviderError {
                    // A cancelled stream still consumed whatever arrived, and the ledger
                    // must know about it or the next request over-estimates its headroom.
                    if case .rateLimited(let retryAfter) = error {
                        await quota.recordRateLimit(model: model, retryAfter: retryAfter)
                    }
                    await health.recordFailure(modelID: model.modelID, error: error)
                    continuation.finish(throwing: error)
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (route, instrumented)
    }

    // MARK: - Logging

    /// Writes the `ai_call` row that makes Settings › Privacy verifiable.
    ///
    /// Recorded for failures too: an egress log that only lists successes understates what
    /// actually left the machine.
    private func logCall(route: Route, capability: CapabilityID, context: RoutingContext,
                         usage: TokenUsage, latencyMS: Int, jobID: Int64?,
                         outcome: String) async {
        let classes = gate.egressClasses(model: route.model, context: context)
        let json = (try? String(decoding: JSONEncoder().encode(classes.map(\.rawValue).sorted()),
                                as: UTF8.self)) ?? "[]"
        let now = Timestamp(clock.now).millis

        do {
            _ = try await database.write { db in
                try db.execute(sql: """
                    INSERT INTO ai_call
                        (job_id, capability, provider_kind, model_id, tier, tokens_in,
                         tokens_out, cached_tokens, cost_usd, latency_ms, outcome,
                         egress_classes, trains_on_data, at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?)
                    """,
                    arguments: [jobID, capability.rawValue, route.model.providerKind.rawValue,
                                route.model.modelID, route.model.tier.rawValue,
                                usage.input, usage.output, usage.cached, latencyMS,
                                outcome, json,
                                route.model.trainsOnData && !classes.isEmpty ? 1 : 0, now])
            }
        } catch {
            logger.error("call log write failed: \(String(describing: error))")
        }
    }

    private static func outcome(for error: ProviderError) -> String {
        switch error {
        case .rateLimited: "rate_limited"
        case .timeout: "timeout"
        case .cancelled: "cancelled"
        case .malformedResponse: "schema_error"
        default: "provider_error"
        }
    }

    /// Stable across launches — `hashValue` is not, and a cache keyed on it would miss
    /// every time.
    static func hash(request: CompletionRequest, model: String) -> String {
        var hasher = SHA256()
        hasher.update(data: Data(model.utf8))
        hasher.update(data: Data((request.system ?? "").utf8))
        for message in request.messages {
            hasher.update(data: Data(message.role.rawValue.utf8))
            hasher.update(data: Data(message.content.utf8))
        }
        hasher.update(data: Data((request.jsonSchema ?? "").utf8))
        hasher.update(data: withUnsafeBytes(of: request.temperature) { Data($0) })
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
