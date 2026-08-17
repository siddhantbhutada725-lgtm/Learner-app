import Foundation
import GRDB
import LearningCore
import Persistence
import AIKit
import FeatureSettings
import OSLog

/// Owns the AI stack and assembles the Settings screen from it.
///
/// The feature target stays pure — it takes a model and renders it. Loading, health probing,
/// and the egress query live here.
@MainActor
@Observable
public final class AIStore {
    public let catalogue: ModelCatalogue
    public let quota: QuotaLedger
    public let health: HealthCache
    public let cache: ResponseCache
    public let router: ModelRouter
    public let jobs: AIJobQueue
    public let dispatcher: ProviderDispatcher
    public let prompts: PromptRegistry

    private let database: AppDatabase
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "ai")

    public private(set) var screen: AIModelsScreen?
    public private(set) var localOnlyMode = false

    /// `factory` exists so tests can script what a model says.
    ///
    /// Without it no `AppShellTests` case could cover a model-dependent path at all — the
    /// dispatcher would build a live provider, find nothing configured, and fail at routing
    /// before reaching the behaviour under test. That is why the recap's card test had to
    /// stub the callback rather than exercise generation, and why `dispute()` sending the
    /// learner's actual answer went unpinned after being fixed.
    public init(database: AppDatabase, paths: StoragePaths, clock: any Clock,
                factory: (any ProviderFactory)? = nil) {
        self.database = database
        self.clock = clock

        let catalogue = ModelCatalogue(database: database, clock: clock)
        let quota = QuotaLedger(database: database, clock: clock)
        let health = HealthCache(clock: clock)
        let cache = ResponseCache(database: database, clock: clock)
        let router = ModelRouter(catalogue: catalogue, quota: quota, health: health)

        self.catalogue = catalogue
        self.quota = quota
        self.health = health
        self.cache = cache
        self.router = router
        self.jobs = AIJobQueue(database: database, clock: clock)
        self.dispatcher = ProviderDispatcher(
            router: router, quota: quota, health: health, cache: cache,
            factory: factory ?? LiveProviderFactory(), database: database,
            clock: clock)
        self.prompts = PromptRegistry(
            bundledDirectory: Bundle.main.bundleURL
                .appending(path: "Contents/Resources/prompts/capabilities"),
            overrideDirectory: paths.prompts)
    }

    /// After first frame. Requeues interrupted jobs and loads the Settings model.
    public func start() async {
        let recovered = await jobs.start()
        if recovered > 0 { logger.info("requeued \(recovered) interrupted AI job(s)") }
        await refresh()
    }

    public func setLocalOnlyMode(_ enabled: Bool) {
        localOnlyMode = enabled
        Task { await refresh() }
    }

    /// The routing context the rest of the app should use.
    public func context(dataClasses: Set<DataClass> = [.studyContent],
                        isOnline: Bool = true) -> RoutingContext {
        RoutingContext(isOnline: isOnline, dataClasses: dataClasses,
                       localOnlyMode: localOnlyMode)
    }

    // MARK: - Settings

    public func refresh() async {
        let models = await catalogue.models()

        // Providers, with a live reachability probe. Cheap, and "Ollama isn't running" is
        // the single most common configuration question.
        var providerRows: [AIModelsScreen.ProviderRow] = []
        let grouped = Dictionary(grouping: models, by: \.providerID)

        for (providerID, providerModels) in grouped.sorted(by: { $0.key < $1.key }) {
            guard let first = providerModels.first else { continue }
            let probe = (try? LiveProviderFactory().provider(for: first))
            let reachable = await probe?.health() ?? .unreachable

            providerRows.append(.init(
                id: providerID,
                name: first.providerKind.rawValue,
                isLocal: first.isLocal,
                isReachable: reachable.isReachable,
                modelNames: providerModels.map(\.modelID),
                trainsOnData: first.trainsOnData,
                detail: reachable.detail
            ))
        }

        var quotaRows: [AIModelsScreen.QuotaRow] = []
        for model in models {
            let headroom = await quota.headroom(for: model)
            // `??` takes an autoclosure, which cannot be async — so this is spelled out.
            var reset = headroom.blockedUntil
            if reset == nil { reset = await quota.nextReset(for: model) }
            quotaRows.append(.init(
                id: model.modelID,
                modelName: model.modelID,
                fraction: model.tier.isUnlimited ? nil : headroom.fraction,
                resetsAt: reset
            ))
        }

        screen = AIModelsScreen(
            providers: providerRows,
            quotas: quotaRows,
            egress: await egressRows(),
            spentThisMonth: await quota.spent(since: Timestamp(clock.now.addingTimeInterval(-30 * 86_400))),
            localOnlyMode: localOnlyMode,
            unlimitedCallShare: await unlimitedShare()
        )
    }

    /// Straight from `ai_call`. The Settings claim is only worth making because it is a
    /// query over recorded fact rather than a restatement of intent.
    private func egressRows() async -> [AIModelsScreen.EgressRow] {
        let since = Timestamp(clock.now.addingTimeInterval(-30 * 86_400)).millis
        let rows = (try? await database.read { db -> [(String, Int, String, Int)] in
            try Row.fetchAll(db, sql: """
                SELECT model_id, count(*) AS n, egress_classes, max(trains_on_data) AS trains
                FROM ai_call WHERE at >= ?
                GROUP BY model_id, egress_classes
                ORDER BY n DESC
                """, arguments: [since])
            .map { ($0["model_id"], $0["n"], $0["egress_classes"], $0["trains"]) }
        }) ?? []

        return rows.map { modelID, count, classesJSON, trains in
            let classes = (try? JSONDecoder().decode([String].self,
                                                     from: Data(classesJSON.utf8))) ?? []
            return .init(id: "\(modelID)-\(classesJSON)", modelName: modelID,
                         callCount: count, dataClasses: classes, trainsOnData: trains == 1)
        }
    }

    private func unlimitedShare() async -> Double {
        let since = Timestamp(clock.now.addingTimeInterval(-30 * 86_400)).millis
        let counts = (try? await database.read { db -> (Int, Int) in
            let total = try Int.fetchOne(db, sql: "SELECT count(*) FROM ai_call WHERE at >= ?",
                                         arguments: [since]) ?? 0
            let unlimited = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM ai_call WHERE at >= ? AND tier <= 1
                """, arguments: [since]) ?? 0
            return (total, unlimited)
        }) ?? (0, 0)

        guard counts.0 > 0 else { return 1 }
        return Double(counts.1) / Double(counts.0)
    }
}
