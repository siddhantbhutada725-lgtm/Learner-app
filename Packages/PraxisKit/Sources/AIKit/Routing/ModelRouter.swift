import Foundation
import LearningCore
import OSLog

/// Rolling per-model reliability, so a provider that started timing out is routed around
/// automatically rather than merely feeling slow.
public actor HealthCache {
    private struct Record {
        var latencies: [Int] = []
        var failures: Int = 0
        var successes: Int = 0
        var deadUntil: Date?
    }

    private var records: [String: Record] = [:]
    private let clock: any Clock
    private let window = 50

    public init(clock: any Clock) { self.clock = clock }

    public func recordSuccess(modelID: String, latencyMS: Int) {
        var record = records[modelID] ?? Record()
        record.latencies.append(latencyMS)
        if record.latencies.count > window { record.latencies.removeFirst() }
        record.successes += 1
        record.deadUntil = nil
        records[modelID] = record
    }

    public func recordFailure(modelID: String, error: ProviderError) {
        var record = records[modelID] ?? Record()
        record.failures += 1
        // A model id that no longer resolves is not a blip — free tiers retire models with
        // no notice, and hammering a dead name wastes every request behind it.
        if case .modelNotFound = error {
            record.deadUntil = clock.now.addingTimeInterval(3600)
        }
        records[modelID] = record
    }

    public func isHealthy(_ modelID: String) -> Bool {
        guard let record = records[modelID] else { return true }   // unknown is innocent
        if let deadUntil = record.deadUntil, deadUntil > clock.now { return false }

        let total = record.successes + record.failures
        guard total >= 5 else { return true }
        return Double(record.failures) / Double(total) < 0.5
    }

    public func p50Latency(_ modelID: String) -> Int? {
        guard let latencies = records[modelID]?.latencies, !latencies.isEmpty else { return nil }
        return latencies.sorted()[latencies.count / 2]
    }

    public func snapshot() -> [String: (successes: Int, failures: Int, p50: Int?)] {
        records.mapValues { ($0.successes, $0.failures, p50Latency($0.latencies.first.map(String.init) ?? "")) }
    }
}

/// Chooses where a capability runs.
///
/// The order is deliberate and is the whole algorithm: **unlimited tiers first, then
/// quota-limited ordered by headroom**. Not cheapest-first — under ADR-021 everything is
/// free, so the only thing worth optimising is how long the free tiers last
/// (`docs/10 § 5`).
public actor ModelRouter {
    private let catalogue: ModelCatalogue
    private let quota: QuotaLedger
    private let health: HealthCache
    private let gate: DispatchGate
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "router")

    public init(catalogue: ModelCatalogue, quota: QuotaLedger, health: HealthCache,
                gate: DispatchGate = DispatchGate()) {
        self.catalogue = catalogue
        self.quota = quota
        self.health = health
        self.gate = gate
    }

    public func route(capability: CapabilityID, context: RoutingContext) async throws -> Route {
        guard let descriptor = CapabilityRegistry.descriptor(capability) else {
            throw RoutingFailure.unknownCapability(capability)
        }

        let all = await catalogue.models()

        // An explicit choice outranks the table — but never the gates.
        if let override = context.userOverride,
           let model = all.first(where: { $0.modelID == override }) {
            try gate.authorize(model: model, context: context)
            try await quota.authorize(model, estimatedTokens: context.estimatedInputTokens)
            return Route(model: model, capability: capability,
                         isDegraded: model.tier < descriptor.preferredTier)
        }

        // A per-request escalation raises *both* bounds. Raising only the floor would be
        // useless for the case it exists for: `grade_free_text` prefers T1, so T1 is also
        // its ceiling, and a disputed grade asking for "a higher tier" would find the cloud
        // model excluded by the ceiling and re-grade with the model that was just disputed
        // — or find nothing at all. The gates below still decide what is reachable, so this
        // can widen the table's preference without widening what is permitted.
        let ceiling = max(descriptor.preferredTier, context.minimumTier ?? descriptor.floorTier)
        let floor = max(descriptor.floorTier, context.minimumTier ?? descriptor.floorTier)

        var candidates = all
            .filter(\.isEnabled)
            .filter { $0.tier <= ceiling }
            .filter { $0.tier >= floor }
            .filter { !context.priorFailures.contains($0.modelID) }
            .filter { gate.permits(model: $0, context: context) }
            .filter { $0.contextTokens > context.estimatedInputTokens }

        for model in candidates where !(await health.isHealthy(model.modelID)) {
            candidates.removeAll { $0.modelID == model.modelID }
        }

        if let budgetMS = context.latencyBudgetMS {
            var withinBudget: [ModelDescriptor] = []
            for model in candidates {
                let p50 = await health.p50Latency(model.modelID)
                if p50 == nil || p50! < budgetMS { withinBudget.append(model) }
            }
            // Only apply the latency filter if it leaves anything — a slow answer beats no
            // answer.
            if !withinBudget.isEmpty { candidates = withinBudget }
        }

        guard !candidates.isEmpty else {
            throw try await noCandidateFailure(descriptor: descriptor, context: context, all: all)
        }

        // Unlimited tiers first. Among quota-limited, most headroom first.
        let unlimited = candidates.filter(\.tier.isUnlimited)
            .sorted { ($0.tier.rawValue, $1.modelID) > ($1.tier.rawValue, $0.modelID) }
        let metered = await quota.filterAvailable(
            candidates.filter { !$0.tier.isUnlimited },
            estimatedTokens: context.estimatedInputTokens
        )

        // Preferred tier wins when it is available at all; only then do we drop.
        let ordered = (metered + unlimited).sorted {
            abs($0.tier.rawValue - descriptor.preferredTier.rawValue)
                < abs($1.tier.rawValue - descriptor.preferredTier.rawValue)
        }

        guard let chosen = ordered.first else {
            throw try await noCandidateFailure(descriptor: descriptor, context: context, all: all)
        }

        let route = Route(model: chosen, capability: capability,
                          isDegraded: chosen.tier < descriptor.preferredTier)
        if route.isDegraded {
            logger.info("""
                \(capability.rawValue, privacy: .public) degraded to \
                \(chosen.modelID, privacy: .public)
                """)
        }
        return route
    }

    /// The next thing to try after a failure, or nil when the ladder is exhausted.
    public func fallback(after route: Route, error: ProviderError,
                         context: RoutingContext) async -> Route? {
        guard error.shouldFallOver else { return nil }

        if case .rateLimited(let retryAfter) = error {
            await quota.recordRateLimit(model: route.model, retryAfter: retryAfter)
        }
        await health.recordFailure(modelID: route.model.modelID, error: error)

        var next = context
        next.priorFailures.insert(route.model.modelID)
        return try? await self.route(capability: route.capability, context: next)
    }

    /// Turns "nothing available" into the specific reason, so the UI can say something true
    /// instead of "something went wrong".
    private func noCandidateFailure(descriptor: CapabilityDescriptor,
                                    context: RoutingContext,
                                    all: [ModelDescriptor]) async throws -> RoutingFailure {
        let inTier = all.filter { $0.tier <= descriptor.preferredTier && $0.tier >= descriptor.floorTier }

        if inTier.isEmpty {
            return .noModelConfigured(capability: descriptor.id)
        }

        // Checked before quota: a prompt that fits nowhere is not a waiting problem, and
        // telling the user to wait for a window would send them after the wrong fix.
        let largestContext = inTier.map(\.contextTokens).max() ?? 0
        if context.estimatedInputTokens >= largestContext {
            return .contextTooLarge(tokens: context.estimatedInputTokens,
                                    largestContext: largestContext)
        }
        if context.mustStayLocal && !inTier.contains(where: \.isLocal) {
            return .privateDataNoLocalModel
        }
        if !context.isOnline && !inTier.contains(where: \.isLocal) {
            return .offline
        }
        if inTier.contains(where: { !$0.isFree }) && !inTier.contains(where: \.isFree) {
            return .paidModelBlocked(model: inTier.first { !$0.isFree }!.modelID)
        }

        // Already-tried-and-failed is checked before quota, because it is the reason that
        // fits when only one model is configured — and reporting a local model's timeout as
        // a free-tier quota problem sends the user after a fix that does not exist.
        let exhausted = inTier.filter { context.priorFailures.contains($0.modelID) }
        if exhausted.count == inTier.count, !exhausted.isEmpty {
            return .allCandidatesFailed(models: exhausted.map(\.modelID).sorted())
        }

        // Everything else was filtered by quota. Report when the soonest window reopens.
        var soonest: Timestamp?
        for model in inTier where !model.tier.isUnlimited {
            if let reset = await quota.nextReset(for: model) {
                soonest = min(soonest ?? reset, reset)
            }
        }
        return .quotaExhausted(resetAt: soonest)
    }
}
