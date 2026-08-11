import Foundation
import GRDB
import LearningCore
import Persistence
import OSLog

/// The configured providers and models, cached in memory.
///
/// Model configuration lives in the database rather than in code (ADR-021, `docs/10 § 10`):
/// free tiers change their limits and retire model ids without notice, and that should be a
/// row edit rather than a release.
public actor ModelCatalogue {
    private let database: AppDatabase
    private let clock: any Clock
    private var cached: [ModelDescriptor]?
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "catalogue")

    public init(database: AppDatabase, clock: any Clock) {
        self.database = database
        self.clock = clock
    }

    public func models() async -> [ModelDescriptor] {
        if let cached { return cached }
        let loaded = (try? await load()) ?? []
        cached = loaded
        return loaded
    }

    public func invalidate() { cached = nil }

    public func model(id: String) async -> ModelDescriptor? {
        await models().first { $0.modelID == id }
    }

    private func load() async throws -> [ModelDescriptor] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.*, p.kind AS provider_kind, p.is_local AS provider_local,
                       p.trains_on_data, p.enabled AS provider_enabled
                FROM model m
                JOIN provider p ON p.id = m.provider_id AND p.deleted_at IS NULL
                ORDER BY p.priority, m.tier DESC, m.model_id
                """).compactMap(Self.decode)
        }
    }

    private static func decode(_ row: Row) -> ModelDescriptor? {
        guard let kind = ProviderKind(rawValue: row["provider_kind"]),
              let tier = ModelTier(rawValue: row["tier"]) else { return nil }

        return ModelDescriptor(
            id: row["id"], providerID: row["provider_id"], providerKind: kind,
            modelID: row["model_id"], tier: tier,
            contextTokens: row["context_tokens"], maxOutputTokens: row["max_output_tokens"],
            inputCostPerMTok: row["input_cost_per_mtok"],
            outputCostPerMTok: row["output_cost_per_mtok"],
            supportsJSONSchema: (row["supports_json_schema"] as Int) == 1,
            isEnabled: (row["enabled"] as Int) == 1 && (row["provider_enabled"] as Int) == 1,
            trainsOnData: (row["trains_on_data"] as Int) == 1,
            requestsPerMinute: row["requests_per_minute"],
            requestsPerDay: row["requests_per_day"],
            tokensPerDay: row["tokens_per_day"]
        )
    }

    // MARK: - Configuration

    public struct ProviderSpec: Sendable {
        public let kind: ProviderKind
        public let displayName: String
        public let baseURL: String?
        public let keychainRef: String?
        public let trainsOnData: Bool
        public let models: [ModelSpec]

        public init(kind: ProviderKind, displayName: String, baseURL: String? = nil,
                    keychainRef: String? = nil, trainsOnData: Bool = false,
                    models: [ModelSpec]) {
            self.kind = kind; self.displayName = displayName; self.baseURL = baseURL
            self.keychainRef = keychainRef; self.trainsOnData = trainsOnData
            self.models = models
        }
    }

    public struct ModelSpec: Sendable {
        public let modelID: String
        public let tier: ModelTier
        public let contextTokens: Int
        public let supportsJSONSchema: Bool
        public let requestsPerMinute: Int?
        public let requestsPerDay: Int?
        public let tokensPerDay: Int?

        public init(modelID: String, tier: ModelTier, contextTokens: Int = 32_768,
                    supportsJSONSchema: Bool = false, requestsPerMinute: Int? = nil,
                    requestsPerDay: Int? = nil, tokensPerDay: Int? = nil) {
            self.modelID = modelID; self.tier = tier; self.contextTokens = contextTokens
            self.supportsJSONSchema = supportsJSONSchema
            self.requestsPerMinute = requestsPerMinute; self.requestsPerDay = requestsPerDay
            self.tokensPerDay = tokensPerDay
        }
    }

    @discardableResult
    public func addProvider(_ spec: ProviderSpec) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        let id = try await database.write { db -> Int64 in
            try db.execute(sql: """
                INSERT INTO provider (uuid, kind, display_name, base_url, keychain_ref,
                                      is_local, trains_on_data, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                arguments: [UUID().uuidString, spec.kind.rawValue, spec.displayName,
                            spec.baseURL, spec.keychainRef, spec.kind.isLocal ? 1 : 0,
                            spec.trainsOnData ? 1 : 0, now, now])
            let providerID = db.lastInsertedRowID

            for model in spec.models {
                try db.execute(sql: """
                    INSERT INTO model (provider_id, model_id, tier, context_tokens,
                                       supports_json_schema, is_local, requests_per_minute,
                                       requests_per_day, tokens_per_day, created_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    arguments: [providerID, model.modelID, model.tier.rawValue,
                                model.contextTokens, model.supportsJSONSchema ? 1 : 0,
                                spec.kind.isLocal ? 1 : 0, model.requestsPerMinute,
                                model.requestsPerDay, model.tokensPerDay, now])
            }
            return providerID
        }
        invalidate()
        return id
    }

    /// Suggested starting configuration (`docs/10 § 3`).
    ///
    /// Limits are **indicative** — free tiers move, and Diagnostics warns when a provider
    /// hasn't been reviewed in 180 days. Nothing here is enabled until the user adds it.
    public static let suggestedProviders: [ProviderSpec] = [
        ProviderSpec(
            kind: .ollama, displayName: "Ollama", baseURL: "http://localhost:11434",
            trainsOnData: false,
            models: [
                ModelSpec(modelID: "qwen3:8b", tier: .local, contextTokens: 32_768,
                          supportsJSONSchema: true),
                ModelSpec(modelID: "qwen3:14b", tier: .local, contextTokens: 32_768,
                          supportsJSONSchema: true),
            ]
        ),
        ProviderSpec(
            kind: .gemini, displayName: "Gemini (free tier)",
            baseURL: "https://generativelanguage.googleapis.com",
            keychainRef: "gemini",
            // The real price of a free tier, surfaced everywhere it matters.
            trainsOnData: true,
            models: [
                ModelSpec(modelID: "gemini-2.5-flash", tier: .freeCloud,
                          contextTokens: 1_000_000, supportsJSONSchema: true,
                          requestsPerMinute: 10, requestsPerDay: 250),
                ModelSpec(modelID: "gemini-2.5-flash-lite", tier: .freeCloud,
                          contextTokens: 1_000_000, supportsJSONSchema: true,
                          requestsPerMinute: 15, requestsPerDay: 1000),
            ]
        ),
    ]
}
