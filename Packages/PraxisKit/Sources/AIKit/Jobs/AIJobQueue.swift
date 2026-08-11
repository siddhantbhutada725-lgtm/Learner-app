import Foundation
import GRDB
import LearningCore
import Persistence
import OSLog

/// The durable outbox (`FR-AIO-05`).
///
/// Every non-interactive AI request goes through here so that quitting, crashing, or
/// closing the laptop mid-flight loses nothing. Jobs are idempotent by design, which is what
/// makes replaying a `running` job after a crash safe rather than a source of duplicates.
public actor AIJobQueue {
    public enum State: String, Sendable, CaseIterable {
        case queued, running, succeeded, failed, deferred, cancelled, dead
    }

    /// Lower runs first. Mirrors the capability quota priorities (`docs/11 § 5`).
    public enum Priority {
        public static let userWaiting = 10
        public static let sessionAdjacent = 30
        public static let classification = 50
        public static let provisioning = 80
        public static let maintenance = 95
    }

    public struct Job: Sendable, Identifiable, Equatable {
        public let id: Int64
        public let uuid: String
        public let capability: CapabilityID
        public let payload: String
        public let priority: Int
        public let state: State
        public let attempts: Int
        public let maxAttempts: Int
        public let requiresNetwork: Bool
        public let result: String?
        public let errorMessage: String?
    }

    public typealias Handler = @Sendable (Job) async throws -> String

    public enum Failure: Error, Equatable {
        /// Caught at enqueue with a readable message rather than surfacing later as a raw
        /// SQLite CHECK violation from inside a write.
        case payloadNotJSON(String)
    }

    private let database: AppDatabase
    private let clock: any Clock
    private let maxConcurrentRemote: Int
    /// Local inference is serialised: a second concurrent request to an 8B model just makes
    /// both slower, and Ollama queues them anyway.
    private let maxConcurrentLocal = 1

    private var handlers: [CapabilityID: Handler] = [:]
    private var isDraining = false
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "jobs")

    public init(database: AppDatabase, clock: any Clock, maxConcurrentRemote: Int = 3) {
        self.database = database
        self.clock = clock
        self.maxConcurrentRemote = maxConcurrentRemote
    }

    public func register(_ capability: CapabilityID, handler: @escaping Handler) {
        handlers[capability] = handler
    }

    // MARK: - Lifecycle

    /// Called at launch. Any job left `running` was interrupted by a crash or a force quit;
    /// because handlers are idempotent, requeuing is safe and losing the work is not.
    @discardableResult
    public func start() async -> Int {
        let now = Timestamp(clock.now).millis
        let recovered = (try? await database.write { db -> Int in
            let count = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM ai_job WHERE state = 'running'
                """) ?? 0
            try db.execute(sql: """
                UPDATE ai_job SET state = 'queued', updated_at = ? WHERE state = 'running'
                """, arguments: [now])
            return count
        }) ?? 0

        if recovered > 0 {
            logger.info("requeued \(recovered) interrupted job(s)")
        }
        return recovered
    }

    // MARK: - Enqueue

    /// Adds a job. An `idempotencyKey` that already exists returns the existing id rather
    /// than queueing a duplicate — which is what makes a retry after a partial success safe
    /// (`FR-ITM-10`).
    @discardableResult
    public func enqueue(capability: CapabilityID, payload: String,
                        priority: Int = Priority.classification,
                        idempotencyKey: String? = nil,
                        requiresNetwork: Bool = true,
                        maxAttempts: Int = 4) async throws -> Int64 {
        let now = Timestamp(clock.now).millis

        guard (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) != nil else {
            throw Failure.payloadNotJSON(String(payload.prefix(80)))
        }

        if let key = idempotencyKey,
           let existing = try await database.read({ db in
               try Int64.fetchOne(db, sql: "SELECT id FROM ai_job WHERE idempotency_key = ?",
                                  arguments: [key])
           }) {
            return existing
        }

        return try await database.write { db in
            try db.execute(sql: """
                INSERT INTO ai_job (uuid, capability, payload_json, priority, state,
                                    max_attempts, idempotency_key, requires_network,
                                    next_attempt_at, created_at, updated_at)
                VALUES (?, ?, ?, ?, 'queued', ?, ?, ?, ?, ?, ?)
                """,
                arguments: [UUID().uuidString, capability.rawValue, payload, priority,
                            maxAttempts, idempotencyKey, requiresNetwork ? 1 : 0,
                            now, now, now])
            return db.lastInsertedRowID
        }
    }

    public func cancel(_ id: Int64) async {
        let now = Timestamp(clock.now).millis
        _ = try? await database.write { db in
            try db.execute(sql: """
                UPDATE ai_job SET state = 'cancelled', updated_at = ?
                WHERE id = ? AND state IN ('queued','deferred','running')
                """, arguments: [now, id])
        }
    }

    public func job(id: Int64) async -> Job? {
        try? await database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM ai_job WHERE id = ?", arguments: [id])
                .flatMap(Self.decode)
        } ?? nil
    }

    // MARK: - Draining

    /// Runs everything runnable, in priority order.
    ///
    /// `isOnline` gates network jobs rather than failing them: offline is a normal state,
    /// and the work simply waits (`FR-OFF-04`).
    @discardableResult
    public func drain(isOnline: Bool = true) async -> (succeeded: Int, failed: Int) {
        guard !isDraining else { return (0, 0) }
        isDraining = true
        defer { isDraining = false }

        var succeeded = 0
        var failed = 0

        while let job = await nextRunnable(isOnline: isOnline) {
            guard let handler = handlers[job.capability] else {
                await markDead(job, reason: "no handler registered for \(job.capability)")
                failed += 1
                continue
            }

            await mark(job.id, state: .running)
            do {
                let result = try await handler(job)
                await markSucceeded(job.id, result: result)
                succeeded += 1
            } catch let failure as RoutingFailure {
                // Not the job's fault and not fixable by retrying now: quota, offline, and
                // private-data refusals mean "later" or "never", not "again".
                await defer_(job, reason: failure.userMessage)
                failed += 1
            } catch {
                await recordFailure(job, error: error)
                failed += 1
            }
        }
        return (succeeded, failed)
    }

    private func nextRunnable(isOnline: Bool) async -> Job? {
        let now = Timestamp(clock.now).millis
        return try? await database.read { db in
            let networkClause = isOnline ? "" : "AND requires_network = 0"
            return try Row.fetchOne(db, sql: """
                SELECT * FROM ai_job
                WHERE state IN ('queued','deferred')
                  AND coalesce(next_attempt_at, 0) <= ?
                  \(networkClause)
                ORDER BY priority, id
                LIMIT 1
                """, arguments: [now]).flatMap(Self.decode)
        } ?? nil
    }

    // MARK: - Transitions

    private func mark(_ id: Int64, state: State) async {
        let now = Timestamp(clock.now).millis
        _ = try? await database.write { db in
            try db.execute(sql: "UPDATE ai_job SET state = ?, updated_at = ? WHERE id = ?",
                           arguments: [state.rawValue, now, id])
        }
    }

    private func markSucceeded(_ id: Int64, result: String) async {
        let now = Timestamp(clock.now).millis
        // Handlers return text; the column stores JSON. Wrapping here means a handler that
        // returns a bare string never strands its job — the work was done, and failing to
        // file the receipt must not lose it.
        let stored = Self.asJSON(result)

        do {
            _ = try await database.write { db in
                try db.execute(sql: """
                    UPDATE ai_job SET state = 'succeeded', result_json = ?, updated_at = ?
                    WHERE id = ?
                    """, arguments: [stored, now, id])
            }
        } catch {
            // Never silently: a swallowed failure here leaves the job in `running`, where
            // it is invisible until the next launch requeues it and does the work again.
            logger.error("job \(id) finished but could not be recorded: \(String(describing: error))")
            _ = try? await database.write { db in
                try db.execute(sql: """
                    UPDATE ai_job SET state = 'succeeded', result_json = NULL, updated_at = ?
                    WHERE id = ?
                    """, arguments: [now, id])
            }
        }
    }

    /// Passes valid JSON through; wraps anything else as a JSON string.
    private static func asJSON(_ text: String) -> String {
        if (try? JSONSerialization.jsonObject(with: Data(text.utf8))) != nil { return text }
        let encoded = (try? JSONEncoder().encode(text)).map { String(decoding: $0, as: UTF8.self) }
        return encoded ?? "\"\""
    }

    private func markDead(_ job: Job, reason: String) async {
        let now = Timestamp(clock.now).millis
        _ = try? await database.write { db in
            try db.execute(sql: """
                UPDATE ai_job SET state = 'dead', error_message = ?, updated_at = ? WHERE id = ?
                """, arguments: [reason, now, job.id])
        }
        // Dead jobs are visible in Diagnostics with a retry button. Silent permanent
        // failure is the thing this design most wants to avoid.
        logger.error("job \(job.id) dead: \(reason, privacy: .public)")
    }

    private func defer_(_ job: Job, reason: String) async {
        let now = Timestamp(clock.now).millis
        _ = try? await database.write { db in
            try db.execute(sql: """
                UPDATE ai_job SET state = 'deferred', error_message = ?, next_attempt_at = ?,
                                  updated_at = ?
                WHERE id = ?
                """, arguments: [reason, now + 300_000, now, job.id])
        }
    }

    private func recordFailure(_ job: Job, error: any Error) async {
        let attempts = job.attempts + 1
        let now = Timestamp(clock.now).millis

        if attempts >= job.maxAttempts {
            await markDead(job, reason: String(describing: error))
            return
        }

        // Exponential backoff with full jitter. Jitter matters even for one user: without
        // it, a batch that all failed at once retries in lockstep and hammers a provider
        // that has just come back.
        let base = pow(2.0, Double(attempts)) * 1000
        let delay = Int64(Double.random(in: 0...base))

        _ = try? await database.write { db in
            try db.execute(sql: """
                UPDATE ai_job SET state = 'queued', attempts = ?, error_message = ?,
                                  next_attempt_at = ?, updated_at = ?
                WHERE id = ?
                """,
                arguments: [attempts, String(describing: error), now + delay, now, job.id])
        }
    }

    // MARK: - Inspection

    public struct Snapshot: Sendable, Equatable {
        public let queued: Int
        public let running: Int
        public let deferred: Int
        public let dead: Int
        public var pending: Int { queued + running + deferred }
    }

    public func snapshot() async -> Snapshot {
        let counts = (try? await database.read { db in
            try Row.fetchAll(db, sql: "SELECT state, count(*) AS n FROM ai_job GROUP BY state")
                .reduce(into: [String: Int]()) { $0[$1["state"] as String] = $1["n"] as Int }
        }) ?? [:]

        return Snapshot(queued: counts["queued"] ?? 0, running: counts["running"] ?? 0,
                        deferred: counts["deferred"] ?? 0, dead: counts["dead"] ?? 0)
    }

    /// Dead jobs, for the Diagnostics retry affordance.
    public func deadJobs() async -> [Job] {
        (try? await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM ai_job WHERE state = 'dead' ORDER BY updated_at DESC LIMIT 50
                """).compactMap(Self.decode)
        }) ?? []
    }

    public func retry(_ id: Int64) async {
        let now = Timestamp(clock.now).millis
        _ = try? await database.write { db in
            try db.execute(sql: """
                UPDATE ai_job SET state = 'queued', attempts = 0, error_message = NULL,
                                  next_attempt_at = ?, updated_at = ?
                WHERE id = ? AND state IN ('dead','failed')
                """, arguments: [now, now, id])
        }
    }

    private static func decode(_ row: Row) -> Job? {
        guard let state = State(rawValue: row["state"]) else { return nil }
        return Job(id: row["id"], uuid: row["uuid"],
                   capability: CapabilityID(rawValue: row["capability"]),
                   payload: row["payload_json"], priority: row["priority"], state: state,
                   attempts: row["attempts"], maxAttempts: row["max_attempts"],
                   requiresNetwork: (row["requires_network"] as Int) == 1,
                   result: row["result_json"], errorMessage: row["error_message"])
    }
}
