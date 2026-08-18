import Foundation
import GRDB
import LearningCore
import OSLog

/// Persists sessions, their segments, their checkpoints, and every attempt.
///
/// This is the repository where durability is not a preference. An attempt is the user's
/// work — the thing they spent the session producing — and it is written with
/// `writeDurable` before the UI advances (`CLAUDE.md` invariant 3). Checkpoints are
/// durable too, because their entire purpose is surviving the crash that loses everything
/// else (`FR-SES-03`, `FR-SES-04`).
public actor SessionRepository {
    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let events: SQLiteEventJournal
    private let clock: any Clock
    private let policy: SessionPolicy
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "session")

    public init(database: AppDatabase, undo: UndoCoordinator, events: SQLiteEventJournal,
                clock: any Clock, policy: SessionPolicy = SessionPolicy()) {
        self.database = database
        self.undo = undo
        self.events = events
        self.clock = clock
        self.policy = policy
    }

    public enum Failure: Error, Equatable {
        case notFound(Int64)
        case notResumable(Int64)
    }

    /// A session with everything needed to run or resume it.
    public struct Running: Sendable {
        public var session: SessionRecord
        public var segments: [SegmentRecord]
        public var checkpoint: Checkpoint?

        /// Where to land on resume. The checkpoint wins when there is one; otherwise the
        /// first segment that isn't finished.
        public var resumeIndex: Int {
            checkpoint?.segmentIndex
                ?? segments.firstIndex { $0.state == .pending || $0.state == .active }
                ?? 0
        }
    }

    public struct SessionRecord: Sendable, Identifiable, Equatable {
        public let id: Int64
        public var uuid: UUID
        public var skillID: Int64?
        public var kind: SessionKind
        public var startedAt: Timestamp
        public var endedAt: Timestamp?
        public var pausedAt: Timestamp?
        public var plannedMinutes: Int
        public var elapsedSeconds: Int
        public var focusSeconds: Int
        public var state: SessionState
        public var itemsAttempted: Int
        public var itemsCorrect: Int
        public var recap: String?

        public var accuracy: Double {
            itemsAttempted == 0 ? 0 : Double(itemsCorrect) / Double(itemsAttempted)
        }
        public var isResumable: Bool { state == .active || state == .paused }
    }

    public enum SessionState: String, CaseIterable, Sendable {
        case active, paused, completed, abandoned, expired
    }

    public struct SegmentRecord: Sendable, Identifiable, Equatable {
        public let id: Int64
        public var kind: SegmentKind
        public var sortOrder: Int
        public var conceptID: Int64?
        public var content: String?
        public var state: SegmentState
    }

    public enum SegmentState: String, CaseIterable, Sendable {
        case pending, active, done, skipped
    }

    public struct Checkpoint: Sendable, Equatable {
        public var segmentIndex: Int
        public var itemID: Int64?
        /// What they had typed. The difference between losing a keystroke and losing a
        /// paragraph.
        public var draftAnswer: String?
        public var elapsedSeconds: Int
        public var focusSeconds: Int
        public var at: Timestamp

        public init(segmentIndex: Int, itemID: Int64? = nil, draftAnswer: String? = nil,
                    elapsedSeconds: Int = 0, focusSeconds: Int = 0, at: Timestamp) {
            self.segmentIndex = segmentIndex; self.itemID = itemID
            self.draftAnswer = draftAnswer; self.elapsedSeconds = elapsedSeconds
            self.focusSeconds = focusSeconds; self.at = at
        }
    }

    // MARK: - Starting

    /// Opens a session from a plan and writes its segments.
    ///
    /// Durable: the session and its segments land together or not at all, so a crash during
    /// Start can never leave a session with no shape.
    public func begin(_ plan: SessionPlan) async throws -> Running {
        let now = Timestamp(clock.now).millis
        let uuid = UUID()
        let segments = plan.segments

        let sessionID = try await database.writeDurable { db in
            try db.execute(sql: """
                INSERT INTO session (uuid, skill_id, kind, started_at, planned_minutes,
                                     state, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, 'active', ?, ?)
                """, arguments: [uuid.uuidString, plan.skillID, plan.kind.rawValue, now,
                                 plan.plannedMinutes, now, now])
            let sessionID = db.lastInsertedRowID

            for segment in segments {
                try db.execute(sql: """
                    INSERT INTO session_segment (session_id, kind, sort_order, concept_id,
                                                 content_md, state)
                    VALUES (?, ?, ?, ?, ?, 'pending')
                    """, arguments: [sessionID, segment.kind.rawValue, segment.sortOrder,
                                     segment.conceptID, segment.content])
            }
            try db.execute(sql: """
                INSERT INTO session_checkpoint (session_id, at, segment_index)
                VALUES (?, ?, 0)
                """, arguments: [sessionID, now])
            return sessionID
        }

        await events.append(DomainEvent(
            at: Timestamp(clock.now), kind: .sessionStarted, skillID: plan.skillID,
            sessionID: sessionID,
            payload: ["planned_minutes": .int(Int64(plan.plannedMinutes)),
                      "items": .int(Int64(plan.itemCount))]))

        return try await running(id: sessionID) ?? { throw Failure.notFound(sessionID) }()
    }

    // MARK: - Checkpointing (FR-SES-03)

    /// Overwrites the session's single checkpoint row.
    ///
    /// Called on every state transition and on a 10-second heartbeat, so it must stay
    /// cheap: one row, one upsert, no history. The heartbeat is what bounds crash loss to
    /// ten seconds rather than a whole session.
    public func checkpoint(_ checkpoint: Checkpoint, sessionID: Int64) async throws {
        try await database.writeDurable { db in
            try db.execute(sql: """
                INSERT INTO session_checkpoint
                    (session_id, at, segment_index, item_id, draft_answer,
                     elapsed_seconds, focus_seconds)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(session_id) DO UPDATE SET
                    at = excluded.at,
                    segment_index = excluded.segment_index,
                    item_id = excluded.item_id,
                    draft_answer = excluded.draft_answer,
                    elapsed_seconds = excluded.elapsed_seconds,
                    focus_seconds = excluded.focus_seconds
                """, arguments: [sessionID, checkpoint.at.millis, checkpoint.segmentIndex,
                                 checkpoint.itemID, checkpoint.draftAnswer,
                                 checkpoint.elapsedSeconds, checkpoint.focusSeconds])

            // Mirrored onto the session so a query that only wants totals doesn't need to
            // join the checkpoint.
            try db.execute(sql: """
                UPDATE session SET elapsed_seconds = ?, focus_seconds = ?, updated_at = ?
                 WHERE id = ?
                """, arguments: [checkpoint.elapsedSeconds, checkpoint.focusSeconds,
                                 checkpoint.at.millis, sessionID])
        }
    }

    // MARK: - Attempts

    /// Records one graded (or ungraded) attempt.
    ///
    /// Durable, and it moves the session's counters in the same transaction: an attempt
    /// without its tally, or a tally without the attempt behind it, would make the recap
    /// disagree with the history it is summarising.
    @discardableResult
    public func record(_ attempt: Attempt, sessionID: Int64?) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        let countsAsAttempted = attempt.isGraded

        return try await database.writeDurable { db in
            try db.execute(sql: """
                INSERT INTO attempt (uuid, item_id, session_id, started_at, submitted_at,
                                     latency_ms, response_text, is_correct, score,
                                     grading_method, grader_model, feedback_md,
                                     confidence_pre, confidence_post, hints_used,
                                     was_disputed, theta_before, theta_after, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    attempt.uuid.uuidString, attempt.itemID, sessionID,
                    attempt.startedAt.millis, attempt.submittedAt.millis, attempt.latencyMS,
                    attempt.responseText, attempt.isCorrect, attempt.score,
                    attempt.gradingMethod?.rawValue, attempt.graderModel, attempt.feedback,
                    attempt.confidencePre, attempt.confidencePost, attempt.hintsUsed,
                    attempt.wasDisputed ? 1 : 0, attempt.thetaBefore, attempt.thetaAfter, now])
            let attemptID = db.lastInsertedRowID

            try db.execute(sql: """
                UPDATE item
                   SET times_shown = times_shown + 1, last_shown_at = ?, updated_at = ?
                 WHERE id = ?
                """, arguments: [attempt.submittedAt.millis, now, attempt.itemID])

            if let sessionID, countsAsAttempted {
                try db.execute(sql: """
                    UPDATE session
                       SET items_attempted = items_attempted + 1,
                           items_correct = items_correct + ?,
                           updated_at = ?
                     WHERE id = ?
                    """, arguments: [attempt.isCorrect == true ? 1 : 0, now, sessionID])
            }
            return attemptID
        }
    }

    /// Fills in a grade that arrived after the fact — a rubric result, or a re-grade after
    /// a dispute (`FR-ITM-08`).
    public func grade(attemptID: Int64, score: Double, isCorrect: Bool,
                      method: GradingMethod, model: String?, feedback: String?,
                      wasDisputed: Bool = false, sessionID: Int64?) async throws {
        try await database.writeDurable { db in
            // Whether this attempt had already been counted decides if the session tally
            // moves now or was moved when it was recorded.
            let wasGraded = try Bool.fetchOne(db, sql: """
                SELECT score IS NOT NULL FROM attempt WHERE id = ?
                """, arguments: [attemptID]) ?? false

            try db.execute(sql: """
                UPDATE attempt
                   SET score = ?, is_correct = ?, grading_method = ?, grader_model = ?,
                       feedback_md = ?, was_disputed = ?
                 WHERE id = ?
                """, arguments: [score, isCorrect, method.rawValue, model, feedback,
                                 wasDisputed ? 1 : 0, attemptID])

            if let sessionID, !wasGraded {
                try db.execute(sql: """
                    UPDATE session
                       SET items_attempted = items_attempted + 1,
                           items_correct = items_correct + ?
                     WHERE id = ?
                    """, arguments: [isCorrect ? 1 : 0, sessionID])
            }
        }
    }

    // MARK: - Lifecycle

    public func setSegmentState(_ state: SegmentState, sessionID: Int64,
                                sortOrder: Int) async throws {
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: """
                UPDATE session_segment
                   SET state = ?,
                       started_at = CASE WHEN ? = 'active' AND started_at IS NULL
                                         THEN ? ELSE started_at END,
                       ended_at = CASE WHEN ? IN ('done','skipped') THEN ? ELSE ended_at END
                 WHERE session_id = ? AND sort_order = ?
                """, arguments: [state.rawValue, state.rawValue, now, state.rawValue, now,
                                 sessionID, sortOrder])
        }
        if state == .active {
            await events.append(DomainEvent(at: Timestamp(clock.now), kind: .segmentStarted,
                                            sessionID: sessionID,
                                            payload: ["index": .int(Int64(sortOrder))]))
        }
    }

    public func pause(sessionID: Int64) async throws {
        let now = Timestamp(clock.now).millis
        try await database.writeDurable { db in
            try db.execute(sql: """
                UPDATE session SET state = 'paused', paused_at = ?, updated_at = ?
                 WHERE id = ? AND state = 'active'
                """, arguments: [now, now, sessionID])
        }
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .sessionPaused,
                                        sessionID: sessionID))
    }

    public func resume(sessionID: Int64) async throws -> Running {
        guard let existing = try await running(id: sessionID) else {
            throw Failure.notFound(sessionID)
        }
        guard existing.session.isResumable else { throw Failure.notResumable(sessionID) }

        // A session past its window is closed with the credit it earned rather than
        // reopened (`FR-SES-09`). The work happened; it is just no longer today's session.
        if let pausedAt = existing.session.pausedAt,
           policy.hasExpired(pausedAt: pausedAt.date, now: clock.now) {
            try await close(sessionID: sessionID, state: .expired, recap: nil)
            throw Failure.notResumable(sessionID)
        }

        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: """
                UPDATE session SET state = 'active', paused_at = NULL, updated_at = ?
                 WHERE id = ?
                """, arguments: [now, sessionID])
        }
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .sessionResumed,
                                        sessionID: sessionID))
        return try await running(id: sessionID) ?? existing
    }

    public func close(sessionID: Int64, state: SessionState, recap: String?) async throws {
        let now = Timestamp(clock.now).millis
        try await database.writeDurable { db in
            try db.execute(sql: """
                UPDATE session SET state = ?, ended_at = ?, recap_md = ?, updated_at = ?
                 WHERE id = ?
                """, arguments: [state.rawValue, now, recap, now, sessionID])
        }
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .sessionEnded,
                                        sessionID: sessionID,
                                        payload: ["state": .string(state.rawValue)]))
    }

    /// Closes anything left open past its window. Run at launch, before the UI offers to
    /// resume something that should already have expired.
    @discardableResult
    public func expireStaleSessions() async throws -> Int {
        let cutoff = Timestamp(clock.now.addingTimeInterval(-policy.resumeWindowSeconds)).millis
        let now = Timestamp(clock.now).millis
        return try await database.write { db in
            try db.execute(sql: """
                UPDATE session
                   SET state = 'expired', ended_at = ?, updated_at = ?
                 WHERE state IN ('active','paused')
                   AND COALESCE(paused_at, started_at) < ?
                """, arguments: [now, now, cutoff])
            return db.changesCount
        }
    }

    // MARK: - Reading

    /// The session waiting to be resumed, if there is one.
    public func resumable(skillID: Int64? = nil) async throws -> Running? {
        let id = try await database.read { db -> Int64? in
            let clause = skillID.map { _ in "AND skill_id = ?" } ?? ""
            let arguments: StatementArguments = skillID.map { [$0] } ?? []
            return try Int64.fetchOne(db, sql: """
                SELECT id FROM session
                 WHERE state IN ('active','paused') \(clause)
                 ORDER BY started_at DESC LIMIT 1
                """, arguments: arguments)
        }
        guard let id else { return nil }
        return try await running(id: id)
    }

    public func running(id: Int64) async throws -> Running? {
        try await database.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT * FROM session WHERE id = ?",
                                             arguments: [id]) else { return nil }

            let segments = try Row.fetchAll(db, sql: """
                SELECT * FROM session_segment WHERE session_id = ? ORDER BY sort_order
                """, arguments: [id]).map(Self.decodeSegment)

            let checkpoint = try Row.fetchOne(db, sql: """
                SELECT * FROM session_checkpoint WHERE session_id = ?
                """, arguments: [id]).map(Self.decodeCheckpoint)

            return Running(session: Self.decodeSession(row), segments: segments,
                           checkpoint: checkpoint)
        }
    }

    public func attempts(sessionID: Int64) async throws -> [Attempt] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM attempt WHERE session_id = ? ORDER BY submitted_at
                """, arguments: [sessionID]).map(Self.decodeAttempt)
        }
    }

    /// One attempt by id. Needed by the background mistake classifier, which runs long
    /// after the session that produced it has closed.
    public func attempt(id: Int64) async throws -> Attempt? {
        try await database.read { db in
            try Row.fetchOne(db, sql: "SELECT * FROM attempt WHERE id = ?",
                             arguments: [id]).map(Self.decodeAttempt)
        }
    }

    /// Everything `MistakeHeuristic` needs about an attempt that it cannot see for itself.
    ///
    /// One query rather than four, because this runs on every wrong answer and the point of
    /// classifying in the background is not to make the session pay for it.
    ///
    /// **The median is the learner's own, not a constant.** Comparing against a global
    /// number would classify a slow, careful person as confused on every item and a fast one
    /// as careless on every item — the whole signal is *relative to how they normally
    /// answer*. It is taken over the same item kind, since a coding item and an MCQ are not
    /// comparable, and returns 0 when there is not enough history to have a median at all,
    /// which the heuristic reads as "decline".
    public func mistakeSignals(attemptID: Int64, conceptID: Int64?,
                               kind: ItemKind) async throws -> MistakeSignalRow {
        try await database.read { db in
            // Excludes the attempt being classified: an item is not evidence about itself.
            let median = try Double.fetchOne(db, sql: """
                SELECT AVG(latency_ms) FROM (
                    SELECT a.latency_ms FROM attempt a
                      JOIN item i ON i.id = a.item_id
                     WHERE i.kind = ? AND a.id <> ? AND a.latency_ms > 0
                     ORDER BY a.latency_ms
                     LIMIT 2 - (SELECT COUNT(*) FROM attempt a2
                                  JOIN item i2 ON i2.id = a2.item_id
                                 WHERE i2.kind = ? AND a2.id <> ? AND a2.latency_ms > 0) % 2
                    OFFSET (SELECT (COUNT(*) - 1) / 2 FROM attempt a3
                              JOIN item i3 ON i3.id = a3.item_id
                             WHERE i3.kind = ? AND a3.id <> ? AND a3.latency_ms > 0)
                )
                """, arguments: [kind.rawValue, attemptID, kind.rawValue, attemptID,
                                 kind.rawValue, attemptID]) ?? 0

            let confidence = try Int.fetchOne(db, sql: """
                SELECT confidence_post FROM attempt WHERE id = ?
                """, arguments: [attemptID])

            let wasAbandoned = try Bool.fetchOne(db, sql: """
                SELECT COALESCE(TRIM(response_text), '') = '' FROM attempt WHERE id = ?
                """, arguments: [attemptID]) ?? false

            // Answered correctly on this concept before, on some *other* attempt. This is
            // what separates a retrieval failure from never having known it.
            var hasPriorSuccess = false
            var isEstablished = false
            if let conceptID {
                hasPriorSuccess = (try Int.fetchOne(db, sql: """
                    SELECT COUNT(*) FROM attempt a
                      JOIN item_concept ic ON ic.item_id = a.item_id
                     WHERE ic.concept_id = ? AND a.is_correct = 1 AND a.id <> ?
                    """, arguments: [conceptID, attemptID]) ?? 0) > 0

                // Practised at all, by the same measure mastery uses. The difference between
                // a slip and a bad guess on new ground.
                isEstablished = (try Int.fetchOne(db, sql: """
                    SELECT evidence_n FROM concept_mastery WHERE concept_id = ?
                    """, arguments: [conceptID]) ?? 0) > 0
            }

            return MistakeSignalRow(
                medianSeconds: median / 1000,
                confidence: confidence,
                wasAbandoned: wasAbandoned,
                hasPriorSuccess: hasPriorSuccess,
                isEstablished: isEstablished)
        }
    }

    /// The persisted half of `MistakeHeuristic.Signals`. The latency of the attempt itself
    /// is already in hand at the call site, so it is not re-read here.
    public struct MistakeSignalRow: Sendable, Equatable {
        public let medianSeconds: Double
        public let confidence: Int?
        public let wasAbandoned: Bool
        public let hasPriorSuccess: Bool
        public let isEstablished: Bool
    }

    /// Everything `TraitExtractor` needs, aggregated in the database rather than by loading
    /// every attempt ever made.
    ///
    /// Hour bucketing happens here because it needs a calendar and a time zone, which is
    /// environment — `LearningCore` takes the counts already made. `%H` is SQLite's local
    /// hour via `'unixepoch'`/`'localtime'`, which is the hour the learner experienced;
    /// bucketing in UTC would put a 9pm session in a different band twice a year.
    public func traitObservations() async throws -> TraitExtractor.Observations {
        try await database.read { db in
            var completed: [Int] = [], abandoned: [Int] = []
            for row in try Row.fetchAll(db, sql: """
                SELECT state, focus_seconds FROM session
                 WHERE state IN ('completed', 'abandoned', 'expired') AND focus_seconds > 0
                """) {
                let minutes = Int((row["focus_seconds"] as Int) / 60)
                if (row["state"] as String) == "completed" { completed.append(minutes) }
                else { abandoned.append(minutes) }
            }

            var byHour: [Int: TraitExtractor.Tally] = [:]
            for row in try Row.fetchAll(db, sql: """
                SELECT CAST(strftime('%H', submitted_at / 1000, 'unixepoch', 'localtime')
                            AS INTEGER) AS hour,
                       SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) AS correct,
                       COUNT(*) AS total
                  FROM attempt
                 WHERE is_correct IS NOT NULL
                 GROUP BY hour
                """) {
                byHour[row["hour"]] = TraitExtractor.Tally(correct: row["correct"],
                                                           total: row["total"])
            }

            // First and last third of each session by answering order. Sessions with fewer
            // than three attempts are skipped — thirds of a two-item session are not thirds.
            var early = TraitExtractor.Tally(), late = TraitExtractor.Tally()
            for row in try Row.fetchAll(db, sql: """
                WITH ranked AS (
                    SELECT session_id, is_correct,
                           ROW_NUMBER() OVER (PARTITION BY session_id ORDER BY submitted_at)
                             AS position,
                           COUNT(*)     OVER (PARTITION BY session_id) AS n
                      FROM attempt
                     WHERE session_id IS NOT NULL AND is_correct IS NOT NULL
                )
                SELECT CASE WHEN position * 3 <= n THEN 'early'
                            WHEN (position - 1) * 3 >= n * 2 THEN 'late'
                            ELSE 'middle' END AS band,
                       SUM(CASE WHEN is_correct = 1 THEN 1 ELSE 0 END) AS correct,
                       COUNT(*) AS total
                  FROM ranked
                 WHERE n >= 3
                 GROUP BY band
                """) {
                let tally = TraitExtractor.Tally(correct: row["correct"], total: row["total"])
                switch row["band"] as String {
                case "early": early = tally
                case "late":  late = tally
                default: break
                }
            }

            return TraitExtractor.Observations(
                completedMinutes: completed, abandonedMinutes: abandoned,
                accuracyByHour: byHour, early: early, late: late)
        }
    }

    /// Concepts studied since a cutoff, for the planner's "don't reopen what just closed".
    public func recentConcepts(skillID: Int64, since: Date) async throws -> [Int64] {
        try await database.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT DISTINCT ic.concept_id
                  FROM attempt a
                  JOIN item_concept ic ON ic.item_id = a.item_id
                  JOIN session s ON s.id = a.session_id
                 WHERE s.skill_id = ? AND a.submitted_at >= ?
                """, arguments: [skillID, Timestamp(since).millis])
        }
    }

    // MARK: - Decoding

    private static func decodeSession(_ row: Row) -> SessionRecord {
        SessionRecord(
            id: row["id"],
            uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
            skillID: row["skill_id"],
            kind: SessionKind(rawValue: row["kind"]) ?? .study,
            startedAt: Timestamp(millis: row["started_at"]),
            endedAt: (row["ended_at"] as Int64?).map(Timestamp.init(millis:)),
            pausedAt: (row["paused_at"] as Int64?).map(Timestamp.init(millis:)),
            plannedMinutes: row["planned_minutes"],
            elapsedSeconds: row["elapsed_seconds"],
            focusSeconds: row["focus_seconds"],
            state: SessionState(rawValue: row["state"]) ?? .active,
            itemsAttempted: row["items_attempted"],
            itemsCorrect: row["items_correct"],
            recap: row["recap_md"])
    }

    private static func decodeSegment(_ row: Row) -> SegmentRecord {
        SegmentRecord(id: row["id"],
                      kind: SegmentKind(rawValue: row["kind"]) ?? .practice,
                      sortOrder: row["sort_order"],
                      conceptID: row["concept_id"],
                      content: row["content_md"],
                      state: SegmentState(rawValue: row["state"]) ?? .pending)
    }

    private static func decodeCheckpoint(_ row: Row) -> Checkpoint {
        Checkpoint(segmentIndex: row["segment_index"],
                   itemID: row["item_id"],
                   draftAnswer: row["draft_answer"],
                   elapsedSeconds: row["elapsed_seconds"],
                   focusSeconds: row["focus_seconds"],
                   at: Timestamp(millis: row["at"]))
    }

    private static func decodeAttempt(_ row: Row) -> Attempt {
        Attempt(id: row["id"],
                uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
                itemID: row["item_id"],
                sessionID: row["session_id"],
                startedAt: Timestamp(millis: row["started_at"]),
                submittedAt: Timestamp(millis: row["submitted_at"]),
                latencyMS: row["latency_ms"],
                responseText: row["response_text"],
                isCorrect: row["is_correct"],
                score: row["score"],
                gradingMethod: (row["grading_method"] as String?).flatMap(GradingMethod.init),
                graderModel: row["grader_model"],
                feedback: row["feedback_md"],
                confidencePre: row["confidence_pre"],
                confidencePost: row["confidence_post"],
                hintsUsed: row["hints_used"],
                wasDisputed: (row["was_disputed"] as Int) == 1,
                thetaBefore: row["theta_before"],
                thetaAfter: row["theta_after"])
    }
}
