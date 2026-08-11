import Foundation
import GRDB
import LearningCore
import Persistence

/// Exact-match response cache, keyed by a stable hash of the request.
///
/// A cache hit costs zero quota, which is the entire point under a zero-spend
/// configuration: the cheapest free-tier request is the one not made
/// (`docs/10 § 7`).
///
/// Deliberately *not* used for anything where variety is the product — item generation is
/// uncached on purpose, because five identical practice questions is worse than none.
public actor ResponseCache {
    private let database: AppDatabase
    private let clock: any Clock

    public init(database: AppDatabase, clock: any Clock) {
        self.database = database
        self.clock = clock
    }

    public func get(promptHash: String) async -> String? {
        let now = Timestamp(clock.now).millis
        let hit = try? await database.read { db in
            try String.fetchOne(db, sql: """
                SELECT response_json FROM response_cache
                WHERE prompt_hash = ? AND expires_at > ?
                """, arguments: [promptHash, now])
        }
        guard let hit = hit ?? nil else { return nil }

        _ = try? await database.write { db in
            try db.execute(sql: """
                UPDATE response_cache SET hit_count = hit_count + 1 WHERE prompt_hash = ?
                """, arguments: [promptHash])
        }
        return hit
    }

    public func put(promptHash: String, capability: CapabilityID, modelID: String,
                    response: String, policy: CachePolicy) async {
        let now = Timestamp(clock.now).millis
        let expiry: Int64 = switch policy {
        case .none: now                                  // never read back
        case .ttl(let seconds): now + Int64(seconds) * 1000
        // "Permanent" is content-addressed, not eternal: a century is well past the point
        // where anything else about this app still exists.
        case .permanent: now + 100 * 365 * 86_400_000
        }

        _ = try? await database.write { db in
            try db.execute(sql: """
                INSERT INTO response_cache
                    (prompt_hash, capability, model_id, response_json, created_at, expires_at)
                VALUES (?, ?, ?, ?, ?, ?)
                ON CONFLICT(prompt_hash) DO UPDATE SET
                    response_json = excluded.response_json,
                    expires_at = excluded.expires_at
                """,
                arguments: [promptHash, capability.rawValue, modelID, response, now, expiry])
        }
    }

    public func pruneExpired() async {
        let now = Timestamp(clock.now).millis
        _ = try? await database.write { db in
            try db.execute(sql: "DELETE FROM response_cache WHERE expires_at <= ?",
                           arguments: [now])
        }
    }

    public struct Stats: Sendable, Equatable {
        public let entries: Int
        public let totalHits: Int
    }

    public func stats() async -> Stats {
        let result = try? await database.read { db -> (Int, Int) in
            (try Int.fetchOne(db, sql: "SELECT count(*) FROM response_cache") ?? 0,
             try Int.fetchOne(db, sql: "SELECT coalesce(sum(hit_count), 0) FROM response_cache") ?? 0)
        }
        return Stats(entries: result?.0 ?? 0, totalHits: result?.1 ?? 0)
    }
}
