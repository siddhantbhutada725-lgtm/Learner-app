import Foundation
import AIKit
import LearningCore
import Persistence

#if DEBUG
@MainActor
public extension AppEnvironment {
    /// Creates an isolated, deterministic environment for the macOS UI test runner.
    static func uiTesting() async throws -> AppEnvironment {
        let paths = try StoragePaths.applicationSupport(appName: "Praxis-UI-Tests")
        try? FileManager.default.removeItem(at: paths.root)
        try paths.createIfNeeded()

        let environment = AppEnvironment(
            database: try AppDatabase(url: paths.database),
            paths: paths,
            factory: UITestProviderFactory()
        )
        _ = try await environment.ai.catalogue.addProvider(.init(
            kind: .ollama,
            displayName: "UI test provider",
            models: [.init(modelID: "praxis-ui-test", tier: .local,
                           contextTokens: 32_768, supportsJSONSchema: true)]
        ))
        return environment
    }
}

private struct UITestProviderFactory: ProviderFactory {
    func provider(for model: ModelDescriptor) throws -> any ModelProvider {
        UITestProvider()
    }
}

private struct UITestProvider: ModelProvider {
    let kind = ProviderKind.ollama

    func availableModels() async throws -> [String] { ["praxis-ui-test"] }
    func health() async -> ProviderHealth { ProviderHealth(isReachable: true) }

    func complete(_ request: CompletionRequest) async throws -> CompletionResponse {
        CompletionResponse(
            text: Self.graph,
            usage: TokenUsage(),
            modelID: request.model
        )
    }

    private static let graph = """
    {
      "concepts": [
        {"name":"Arrays","summary":"Contiguous indexed storage","difficulty":"easy","est_minutes":20},
        {"name":"Array Traversal","summary":"Visiting each element","difficulty":"easy","est_minutes":20},
        {"name":"Insertion and Deletion","summary":"Updating array contents","difficulty":"medium","est_minutes":25},
        {"name":"Searching","summary":"Finding values in arrays","difficulty":"easy","est_minutes":20},
        {"name":"Sorting","summary":"Ordering array values","difficulty":"medium","est_minutes":30},
        {"name":"Two-Dimensional Arrays","summary":"Working with nested indexed data","difficulty":"medium","est_minutes":25},
        {"name":"Dynamic Arrays","summary":"Resizable contiguous storage","difficulty":"medium","est_minutes":25},
        {"name":"Array Complexity","summary":"Time and space costs of array operations","difficulty":"medium","est_minutes":20}
      ],
      "edges": [
        {"from":"Arrays","to":"Array Traversal"},
        {"from":"Arrays","to":"Insertion and Deletion"},
        {"from":"Arrays","to":"Searching"},
        {"from":"Arrays","to":"Sorting"},
        {"from":"Arrays","to":"Two-Dimensional Arrays"},
        {"from":"Arrays","to":"Dynamic Arrays"},
        {"from":"Arrays","to":"Array Complexity"}
      ]
    }
    """
}
#endif
