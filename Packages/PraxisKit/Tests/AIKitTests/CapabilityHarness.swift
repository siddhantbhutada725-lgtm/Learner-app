import Testing
import Foundation
import GRDB
import LearningCore
import Persistence
import TestSupport
@testable import AIKit

// Shared by every capability suite in this target.
//
// A capability is a prompt, a dispatch, a validator, and a mapping into domain types, and
// the interesting failures are all in the last two — so the model is scripted rather than
// real. Extracted from `SessionCapabilityTests` when `GenerateCards` needed the same
// scaffolding; it was file-private there, which is the only reason it lived in one suite.

actor ScriptedModel: ModelProvider {
    nonisolated let kind: ProviderKind = .ollama
    private var responses: [Result<String, ProviderError>]
    private(set) var sawModels: [String] = []
    /// Every prompt it was asked to complete. What reaches the model is often the thing
    /// under test — a slot rendered from the wrong source looks identical from the outside.
    private(set) var sawPrompts: [String] = []

    init(_ responses: [Result<String, ProviderError>]) { self.responses = responses }
    func availableModels() async throws -> [String] { ["local-model"] }
    func health() async -> ProviderHealth { ProviderHealth(isReachable: true) }

    func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        sawModels.append(request.model)
        sawPrompts.append(request.messages.map(\.content).joined(separator: "\n"))
        let next = responses.isEmpty ? .success("{}") : responses.removeFirst()
        switch next {
        case .success(let text):
            return CompletionResponse(text: text, usage: TokenUsage(input: 10, output: 10),
                                      modelID: request.model)
        case .failure(let error): throw error
        }
    }
}

struct ScriptedModelFactory: ProviderFactory {
    let local: ScriptedModel
    let cloud: ScriptedModel
    func provider(for model: ModelDescriptor) throws -> any ModelProvider {
        model.tier == .freeCloud ? cloud : local
    }
}

struct SharedHarness {
    let fixture: Fixtures.TestDatabase
    let dispatcher: ProviderDispatcher
    let prompts: PromptRegistry
    let local: ScriptedModel
    let cloud: ScriptedModel
    func cleanUp() { fixture.cleanUp() }

    static func repositoryRoot() -> URL {
        URL(filePath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    static func make(local localResponses: [Result<String, ProviderError>],
                     cloud cloudResponses: [Result<String, ProviderError>] = [],
                     withCloud: Bool = false) async throws -> SharedHarness {
        let fixture = try Fixtures.TestDatabase.make()
        let clock = TestClock()
        let catalogue = ModelCatalogue(database: fixture.database, clock: clock)
        try await catalogue.addProvider(.init(
            kind: .ollama, displayName: "Ollama",
            models: [.init(modelID: "local-model", tier: .local, supportsJSONSchema: true)]))
        if withCloud {
            try await catalogue.addProvider(.init(
                kind: .gemini, displayName: "Gemini", keychainRef: "gemini",
                models: [.init(modelID: "cloud-model", tier: .freeCloud,
                               contextTokens: 128_000, supportsJSONSchema: true,
                               requestsPerMinute: 10, requestsPerDay: 250)]))
        }

        let quota = QuotaLedger(database: fixture.database, clock: clock)
        let health = HealthCache(clock: clock)
        let localStub = ScriptedModel(localResponses)
        let cloudStub = ScriptedModel(cloudResponses)

        return SharedHarness(
            fixture: fixture,
            dispatcher: ProviderDispatcher(
                router: ModelRouter(catalogue: catalogue, quota: quota, health: health),
                quota: quota, health: health,
                cache: ResponseCache(database: fixture.database, clock: clock),
                factory: ScriptedModelFactory(local: localStub, cloud: cloudStub),
                database: fixture.database, clock: clock),
            prompts: PromptRegistry(bundledDirectory: repositoryRoot()
                .appending(path: "prompts/capabilities")),
            local: localStub, cloud: cloudStub)
    }
}
