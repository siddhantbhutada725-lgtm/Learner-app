import Foundation
import GRDB
import LearningCore
import OSLog

/// Persists diagnostic runs and their responses.
///
/// Every response is written with `writeDurable` before the UI moves to the next question
/// (`CLAUDE.md` invariant 3). A diagnostic is twelve minutes of the user's attention and it
/// is the first thing they ever do in a new skill; losing it to a crash on question twenty
/// is not a recoverable first impression.
public actor DiagnosticRepository {
    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let events: SQLiteEventJournal
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "diagnostic")

    public init(database: AppDatabase, undo: UndoCoordinator,
                events: SQLiteEventJournal, clock: any Clock) {
        self.database = database
        self.undo = undo
        self.events = events
        self.clock = clock
    }

    public enum Failure: Error, Equatable {
        case notFound(Int64)
        case alreadyComplete(Int64)
    }

    /// A run, its pool, and enough state to carry on exactly where it stopped.
    public struct Run: Sendable {
        public let id: Int64
        public let skillID: Int64
        public let pool: [DiagnosticProbe]
        public var state: DiagnosticEngine.State
        public var isComplete: Bool
        public var termination: DiagnosticEngine.Termination?
    }

    // MARK: - Lifecycle

    /// Opens a run. The pool is stored verbatim, because a resumed diagnostic that offered
    /// different questions would be a different measurement.
    public func startRun(skillID: Int64, pool: [DiagnosticProbe],
                         engine: DiagnosticEngine = .init()) async throws -> Run {
        let now = clock.now
        let state = engine.start(at: now)
        let encoded = String(decoding: try JSONEncoder().encode(pool), as: UTF8.self)
        let millis = Timestamp(now).millis

        let id = try await database.writeDurable { db in
            try db.execute(sql: """
                INSERT INTO diagnostic_run
                  (uuid, skill_id, started_at, theta, total_information, state,
                   probe_pool_json, created_at)
                VALUES (?, ?, ?, ?, ?, 'active', ?, ?)
                """, arguments: [UUID().uuidString, skillID, millis, state.theta,
                                 state.totalInformation, encoded, millis])
            return db.lastInsertedRowID
        }

        await events.append(DomainEvent(at: Timestamp(now), kind: .diagnosticStarted,
                                        skillID: skillID,
                                        payload: ["probe_pool": .int(Int64(pool.count))]))
        return Run(id: id, skillID: skillID, pool: pool, state: state, isComplete: false)
    }

    /// Records one answered probe and the estimate it produced.
    ///
    /// Durable, and the response and the estimate move together in one transaction — a
    /// response without its θ, or a θ without the response that justified it, would leave
    /// the run unable to explain itself.
    public func record(_ response: DiagnosticResponse, runID: Int64,
                       state: DiagnosticEngine.State) async throws {
        let sortOrder = state.responses.count - 1
        try await database.writeDurable { db in
            try db.execute(sql: """
                INSERT OR REPLACE INTO diagnostic_response
                  (run_id, probe_id, concept_id, difficulty, guessing, outcome,
                   latency_ms, confidence, answered_at, sort_order)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [runID, response.probeID, response.conceptID,
                                 response.difficulty, response.guessing,
                                 response.outcome.rawValue,
                                 Int(response.latencySeconds * 1000),
                                 response.confidence,
                                 Timestamp(response.at).millis, sortOrder])

            try db.execute(sql: """
                UPDATE diagnostic_run SET theta = ?, total_information = ? WHERE id = ?
                """, arguments: [state.theta, state.totalInformation, runID])
        }
    }

    public func complete(runID: Int64, termination: DiagnosticEngine.Termination,
                         state: DiagnosticEngine.State) async throws {
        let now = Timestamp(clock.now).millis
        try await database.writeDurable { db in
            try db.execute(sql: """
                UPDATE diagnostic_run
                   SET state = 'completed', ended_at = ?, termination = ?,
                       theta = ?, total_information = ?
                 WHERE id = ?
                """, arguments: [now, Self.encode(termination), state.theta,
                                 state.totalInformation, runID])
        }
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .diagnosticCompleted,
                                        payload: [
                                            "probes": .int(Int64(state.probeCount)),
                                            "theta": .double(state.theta),
                                            "termination": .string(Self.encode(termination)),
                                        ]))
    }

    public func abandon(runID: Int64) async throws {
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: """
                UPDATE diagnostic_run SET state = 'abandoned', ended_at = ? WHERE id = ?
                """, arguments: [now, runID])
        }
    }

    // MARK: - Reading

    /// The run still in progress for a skill, rebuilt to the exact state it stopped in.
    public func activeRun(skillID: Int64) async throws -> Run? {
        try await run(matching: "skill_id = ? AND state = 'active'", arguments: [skillID])
    }

    public func run(id: Int64) async throws -> Run? {
        try await run(matching: "id = ?", arguments: [id])
    }

    /// The most recent completed run, for "you were placed here on 3 March".
    public func lastCompletedRun(skillID: Int64) async throws -> Run? {
        try await run(matching: "skill_id = ? AND state = 'completed'", arguments: [skillID])
    }

    private func run(matching clause: String, arguments: StatementArguments) async throws -> Run? {
        try await database.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT * FROM diagnostic_run WHERE \(clause) ORDER BY started_at DESC LIMIT 1
                """, arguments: arguments) else { return nil }

            let id: Int64 = row["id"]
            let responses = try Row.fetchAll(db, sql: """
                SELECT * FROM diagnostic_response WHERE run_id = ? ORDER BY sort_order
                """, arguments: [id]).map(Self.decodeResponse)

            let pool = (try? JSONDecoder().decode(
                [DiagnosticProbe].self,
                from: Data((row["probe_pool_json"] as String).utf8))) ?? []

            let state = DiagnosticEngine.State(
                theta: row["theta"],
                totalInformation: row["total_information"],
                responses: responses,
                startedAt: Timestamp(millis: row["started_at"]).date)

            return Run(id: id, skillID: row["skill_id"], pool: pool, state: state,
                       isComplete: (row["state"] as String) == "completed",
                       termination: Self.decode(row["termination"]))
        }
    }

    // MARK: - Placement

    /// Writes the placement into `concept_mastery` (`FR-DIA-05`).
    ///
    /// Undoable as one action: a placement the user disagrees with should be revertible in
    /// a single ⌘Z, not concept by concept. Marked `diagnostic_done_at` on the skill in the
    /// same transaction so a half-applied placement cannot look like a finished one.
    public func apply(_ placement: Placement, skillID: Int64, runID: Int64) async throws {
        let now = Timestamp(clock.now).millis
        let rows = placement.entries.map {
            (conceptID: $0.conceptID, theta: $0.mastery.theta, se: $0.mastery.thetaSE,
             evidence: $0.mastery.evidenceCount, score: $0.mastery.score,
             band: $0.band.rawValue)
        }

        try await undo.perform(label: "Apply placement", durable: true) { scope, db in
            for row in rows {
                // A concept the diagnostic could say nothing about keeps its existing row
                // rather than being overwritten with an empty estimate.
                if row.band == Placement.Band.unknown.rawValue,
                   try Bool.fetchOne(db, sql: """
                       SELECT 1 FROM concept_mastery WHERE concept_id = ?
                       """, arguments: [row.conceptID]) == true {
                    continue
                }

                let exists = try Bool.fetchOne(db, sql: """
                    SELECT 1 FROM concept_mastery WHERE concept_id = ?
                    """, arguments: [row.conceptID]) ?? false

                if exists {
                    try scope.update("concept_mastery", id: row.conceptID, set: [
                        "theta": row.theta, "theta_se": row.se,
                        "evidence_n": row.evidence, "mastery_score": row.score,
                        "computed_at": now,
                    ])
                } else {
                    try scope.insert(into: "concept_mastery", values: [
                        "concept_id": row.conceptID, "theta": row.theta,
                        "theta_se": row.se, "evidence_n": row.evidence,
                        "coverage": 0.0, "mastery_score": row.score, "computed_at": now,
                    ])
                }
            }
            try scope.update("skill", id: skillID, set: [
                "diagnostic_done_at": now, "updated_at": now,
            ])
        }

        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .placementApplied,
                                        skillID: skillID,
                                        payload: ["theta": .double(placement.theta),
                                                  "probes": .int(Int64(placement.probeCount))]))
    }

    /// A single concept's placement, overridden by hand (`FR-DIA-06`).
    public func overridePlacement(conceptID: Int64, theta: Double,
                                  conceptName: String) async throws {
        let now = Timestamp(clock.now).millis
        // Hand-set means measured-by-fiat: full confidence, and no longer flagged inferred.
        let score = 100 * min(max((theta - 800) / 1000, 0), 1)

        try await undo.perform(label: "Override placement for “\(conceptName)”") { scope, db in
            let exists = try Bool.fetchOne(db, sql: """
                SELECT 1 FROM concept_mastery WHERE concept_id = ?
                """, arguments: [conceptID]) ?? false

            if exists {
                try scope.update("concept_mastery", id: conceptID, set: [
                    "theta": theta, "theta_se": 200.0, "mastery_score": score,
                    "computed_at": now,
                ])
            } else {
                try scope.insert(into: "concept_mastery", values: [
                    "concept_id": conceptID, "theta": theta, "theta_se": 200.0,
                    "evidence_n": 0, "coverage": 0.0, "mastery_score": score,
                    "computed_at": now,
                ])
            }
        }
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .placementOverridden,
                                        conceptID: conceptID,
                                        payload: ["theta": .double(theta)]))
    }

    // MARK: - Decoding

    private static func decodeResponse(_ row: Row) -> DiagnosticResponse {
        DiagnosticResponse(
            probeID: row["probe_id"],
            conceptID: row["concept_id"],
            difficulty: row["difficulty"],
            guessing: row["guessing"],
            outcome: ProbeOutcome(rawValue: row["outcome"]) ?? .incorrect,
            latencySeconds: Double(row["latency_ms"] as Int) / 1000,
            confidence: row["confidence"],
            at: Timestamp(millis: row["answered_at"]).date)
    }

    private static func encode(_ termination: DiagnosticEngine.Termination) -> String {
        switch termination {
        case .precisionReached: "precision"
        case .probeLimit: "probe_limit"
        case .timeLimit: "time_limit"
        case .poolExhausted: "pool_exhausted"
        }
    }

    private static func decode(_ raw: String?) -> DiagnosticEngine.Termination? {
        switch raw {
        case "precision": .precisionReached
        case "probe_limit": .probeLimit
        case "time_limit": .timeLimit
        case "pool_exhausted": .poolExhausted
        default: nil
        }
    }
}
