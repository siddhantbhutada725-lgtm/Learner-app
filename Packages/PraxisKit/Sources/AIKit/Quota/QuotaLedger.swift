import Foundation
import GRDB
import LearningCore
import Persistence
import OSLog

/// Free-tier accounting.
///
/// Under a zero-spend configuration the scarce resource stops being money and becomes
/// **request quota** — which behaves differently. A dollar budget is one scalar you subtract
/// from; a free tier is a set of independent sliding windows per model that refill on their
/// own schedules. So this tracks windows, not a balance (ADR-021).
///
/// It also keeps cost accounting, unused, so that raising the ceiling above `$0.00` later is
/// one setting rather than a rewrite.
public actor QuotaLedger {
    private let database: AppDatabase
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "quota")

    public init(database: AppDatabase, clock: any Clock) {
        self.database = database
        self.clock = clock
    }

    // MARK: - Headroom

    public struct Headroom: Sendable, Equatable {
        public let modelID: String
        /// 0…1 across whichever window is tightest. 1 for unlimited tiers.
        public let fraction: Double
        public let requestsUsedThisMinute: Int
        public let requestsUsedToday: Int
        public let tokensUsedToday: Int
        public let blockedUntil: Timestamp?

        public var isExhausted: Bool { fraction <= 0 || blockedUntil != nil }
        public var isUnlimited: Bool { fraction >= 1 && requestsUsedToday == 0 }
    }

    public func headroom(for model: ModelDescriptor) async -> Headroom {
        let now = Timestamp(clock.now).millis
        let minuteAgo = now - 60_000
        let dayStart = now - 86_400_000

        let usage = (try? await database.read { db -> (Int, Int, Int, Int64?) in
            let perMinute = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM quota_usage WHERE model_id = ? AND at >= ?
                """, arguments: [model.id, minuteAgo]) ?? 0
            let perDay = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM quota_usage WHERE model_id = ? AND at >= ?
                """, arguments: [model.id, dayStart]) ?? 0
            let tokens = try Int.fetchOne(db, sql: """
                SELECT coalesce(sum(tokens), 0) FROM quota_usage WHERE model_id = ? AND at >= ?
                """, arguments: [model.id, dayStart]) ?? 0
            let blocked = try Int64.fetchOne(db, sql: """
                SELECT max(blocked_until) FROM quota_usage
                WHERE model_id = ? AND blocked_until > ?
                """, arguments: [model.id, now])
            return (perMinute, perDay, tokens, blocked)
        }) ?? (0, 0, 0, nil)

        var fraction = 1.0
        if let limit = model.requestsPerMinute, limit > 0 {
            fraction = min(fraction, Double(limit - usage.0) / Double(limit))
        }
        if let limit = model.requestsPerDay, limit > 0 {
            fraction = min(fraction, Double(limit - usage.1) / Double(limit))
        }
        if let limit = model.tokensPerDay, limit > 0 {
            fraction = min(fraction, Double(limit - usage.2) / Double(limit))
        }

        return Headroom(
            modelID: model.modelID,
            fraction: max(fraction, 0),
            requestsUsedThisMinute: usage.0,
            requestsUsedToday: usage.1,
            tokensUsedToday: usage.2,
            blockedUntil: usage.3.map(Timestamp.init(millis:))
        )
    }

    // MARK: - Authorisation

    /// Throws if this model cannot take another request right now.
    public func authorize(_ model: ModelDescriptor, estimatedTokens: Int) async throws {
        guard !model.isUnlimited || model.tokensPerDay != nil else { return }

        let headroom = await headroom(for: model)
        if let blockedUntil = headroom.blockedUntil {
            throw RoutingFailure.quotaExhausted(resetAt: blockedUntil)
        }
        guard headroom.fraction > 0 else {
            throw RoutingFailure.quotaExhausted(resetAt: await nextReset(for: model))
        }

        // A request that would blow the token ceiling mid-flight is refused before it
        // starts, not discovered as a 429 halfway through a stream.
        if let limit = model.tokensPerDay,
           headroom.tokensUsedToday + estimatedTokens > limit {
            throw RoutingFailure.quotaExhausted(resetAt: await nextReset(for: model))
        }
    }

    /// Candidates that can currently take work, **most headroom first**.
    ///
    /// Not cheapest-first — they are all free. Spreading load across providers is what
    /// delays the moment any single window runs dry.
    public func filterAvailable(_ models: [ModelDescriptor],
                                estimatedTokens: Int) async -> [ModelDescriptor] {
        var scored: [(ModelDescriptor, Double)] = []
        for model in models {
            if (try? await authorize(model, estimatedTokens: estimatedTokens)) != nil {
                scored.append((model, await headroom(for: model).fraction))
            }
        }
        return scored
            .sorted { ($0.1, $1.0.modelID) > ($1.1, $0.0.modelID) }
            .map(\.0)
    }

    // MARK: - Recording

    public func record(model: ModelDescriptor, tokens: Int) async {
        guard !model.isUnlimited || model.tokensPerDay != nil else { return }
        let now = Timestamp(clock.now).millis
        do {
            _ = try await database.write { db in
                try db.execute(sql: "INSERT INTO quota_usage (model_id, at, tokens) VALUES (?, ?, ?)",
                               arguments: [model.id, now, tokens])
            }
        } catch {
            // Deliberately not swallowed. A dropped usage row means the ledger believes
            // there is headroom that the provider knows is already spent — which is how you
            // sail past a free-tier limit and start collecting 429s instead of answers.
            logger.error("""
                LOST quota accounting for \(model.modelID, privacy: .public): \
                \(String(describing: error))
                """)
        }
    }

    /// A 429 is a **routing signal, not an error**.
    ///
    /// Retrying against a wall burns latency and tells us nothing. The window is marked
    /// spent until its reset and routing moves on immediately (`docs/10 § 5`).
    public func recordRateLimit(model: ModelDescriptor, retryAfter: TimeInterval?) async {
        let now = Timestamp(clock.now).millis
        // Without a Retry-After, assume the minute window: the common case, and erring
        // short only costs one more probe.
        let until = now + Int64((retryAfter ?? 60) * 1000)
        _ = try? await database.write { db in
            try db.execute(sql: """
                INSERT INTO quota_usage (model_id, at, tokens, blocked_until) VALUES (?, ?, 0, ?)
                """, arguments: [model.id, now, until])
        }
        logger.warning("""
            \(model.modelID, privacy: .public) rate limited, blocked for \
            \(Int(retryAfter ?? 60))s
            """)
    }

    /// When the tightest window next has room.
    public func nextReset(for model: ModelDescriptor) async -> Timestamp? {
        let now = Timestamp(clock.now).millis
        return try? await database.read { db in
            // The oldest request still inside the minute window falls out first.
            if model.requestsPerMinute != nil,
               let oldest = try Int64.fetchOne(db, sql: """
                   SELECT min(at) FROM quota_usage WHERE model_id = ? AND at >= ?
                   """, arguments: [model.id, now - 60_000]) {
                return Timestamp(millis: oldest + 60_000)
            }
            if model.requestsPerDay != nil || model.tokensPerDay != nil,
               let oldest = try Int64.fetchOne(db, sql: """
                   SELECT min(at) FROM quota_usage WHERE model_id = ? AND at >= ?
                   """, arguments: [model.id, now - 86_400_000]) {
                return Timestamp(millis: oldest + 86_400_000)
            }
            return nil
        } ?? nil
    }

    // MARK: - Cost (retained, always zero)

    /// Kept so that raising the ceiling above `$0.00` is one setting rather than a rewrite.
    /// Under ADR-021 this is always 0, and the Settings pane says so.
    public func spent(since: Timestamp) async -> Double {
        (try? await database.read { db in
            try Double.fetchOne(db, sql: "SELECT coalesce(sum(cost_usd), 0) FROM ai_call WHERE at >= ?",
                                arguments: [since.millis]) ?? 0
        }) ?? 0
    }

    /// Prunes usage rows outside every window. Called on the maintenance path.
    public func pruneExpired() async {
        let cutoff = Timestamp(clock.now).millis - 86_400_000 * 2
        _ = try? await database.write { db in
            try db.execute(sql: "DELETE FROM quota_usage WHERE at < ? AND coalesce(blocked_until, 0) < ?",
                           arguments: [cutoff, Timestamp(self.clock.now).millis])
        }
    }
}
