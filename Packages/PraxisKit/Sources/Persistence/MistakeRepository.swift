import Foundation
import GRDB
import LearningCore
import OSLog

/// Mistakes, the patterns they form, and the learner model.
///
/// Two invariants live here rather than in the schema, because SQLite cannot express either.
///
/// **`FR-MIS-08` — the learner's own categorisation is sticky.** Once someone says "no, that
/// was carelessness, not a misunderstanding", no later classification pass may overwrite it.
/// `reclassify` enforces that by refusing rather than by writing, so a re-run of the
/// classification job over old attempts cannot quietly undo a correction.
///
/// **`FR-LMD-02` — no unsourced beliefs.** A trait must arrive with the evidence that
/// justifies it. `docs/04 §4.8` says a trigger enforces this; it cannot, because the rule is
/// "by the end of the transaction" and SQLite has no deferred triggers — an `AFTER INSERT`
/// trigger on `learner_trait` would fire before any evidence row could reference the trait's
/// own id and would reject every insert. It is enforced here by not offering a way to break
/// it: `upsertTrait` takes its evidence as a non-optional argument.
public actor MistakeRepository {
    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let events: SQLiteEventJournal
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "mistakes")

    public init(database: AppDatabase, undo: UndoCoordinator, events: SQLiteEventJournal,
                clock: any Clock) {
        self.database = database
        self.undo = undo
        self.events = events
        self.clock = clock
    }

    public enum Failure: Error, Equatable {
        /// `FR-MIS-08`. Carries the category the learner chose, so a caller can say so.
        case userOverridden(MistakeCategory)
    }

    // MARK: - Recording

    /// Files the interpretation of a wrong answer, or updates it if one already exists.
    ///
    /// Keyed on `attempt_id`, which is unique: classification is idempotent. A retried job,
    /// or a second pass over history, must revise the single interpretation of an attempt
    /// rather than file another — otherwise re-running the classifier turns one wrong answer
    /// into a pattern all by itself.
    ///
    /// Not `writeDurable`: a mistake is a *derived reading* of an attempt that is already
    /// durable. Losing one to a crash costs a re-classification, not the user's work.
    @discardableResult
    public func record(_ mistake: Mistake) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        let id = try await database.write { db -> Int64 in
            if let existing = try Row.fetchOne(
                db, sql: "SELECT id, user_override FROM mistake WHERE attempt_id = ?",
                arguments: [mistake.attemptID]) {
                let existingID: Int64 = existing["id"]
                // A classifier must not walk over a correction. Silently, at least.
                guard (existing["user_override"] as Int) == 0 else { return existingID }
                try db.execute(sql: """
                    UPDATE mistake SET category = ?, subtype = ?, summary = ?, why_md = ?,
                                       fix_md = ?, severity = ?, classified_by = ?
                     WHERE id = ?
                    """, arguments: [mistake.category.rawValue, mistake.subtype,
                                     mistake.summary, mistake.why, mistake.fix,
                                     mistake.severity, mistake.classifiedBy, existingID])
                return existingID
            }

            try db.execute(sql: """
                INSERT INTO mistake (uuid, attempt_id, concept_id, skill_id, category,
                                     subtype, summary, why_md, fix_md, severity,
                                     classified_by, user_override, created_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [UUID().uuidString, mistake.attemptID, mistake.conceptID,
                                 mistake.skillID, mistake.category.rawValue, mistake.subtype,
                                 mistake.summary, mistake.why, mistake.fix, mistake.severity,
                                 mistake.classifiedBy, mistake.userOverride ? 1 : 0,
                                 now])
            return db.lastInsertedRowID
        }
        return id
    }

    /// The learner recategorising a mistake (`FR-MIS-08`). Sets the sticky flag.
    public func recategorise(mistakeID: Int64, as category: MistakeCategory) async throws {
        try await database.write { db in
            try db.execute(sql: """
                UPDATE mistake SET category = ?, user_override = 1, classified_by = 'user'
                 WHERE id = ?
                """, arguments: [category.rawValue, mistakeID])
        }
    }

    /// A classification pass revising its own earlier reading.
    ///
    /// Throws rather than no-ops when the learner has overridden, because a caller looping
    /// over history needs to be able to *count* the ones it was not allowed to touch. A
    /// silent skip is how "the reclassification ran" and "the reclassification did nothing"
    /// become the same log line.
    public func reclassify(mistakeID: Int64, as category: MistakeCategory,
                           by model: String) async throws {
        try await database.write { db in
            guard let row = try Row.fetchOne(
                db, sql: "SELECT category, user_override FROM mistake WHERE id = ?",
                arguments: [mistakeID]) else { return }
            if (row["user_override"] as Int) == 1 {
                let kept = MistakeCategory(rawValue: row["category"]) ?? .conceptual
                throw Failure.userOverridden(kept)
            }
            try db.execute(sql: """
                UPDATE mistake SET category = ?, classified_by = ? WHERE id = ?
                """, arguments: [category.rawValue, model, mistakeID])
        }
    }

    /// Hides a mistake without destroying it (`FR-MIS-09`). Undoable, like every other
    /// destructive action.
    public func dismiss(mistakeID: Int64) async throws {
        let now = Timestamp(clock.now).millis
        try await undo.perform(label: "Dismiss mistake") { scope, _ in
            try scope.update("mistake", id: mistakeID, set: ["dismissed_at": now])
        }
    }

    // MARK: - Reading

    /// Mistakes that are still standing, newest first.
    public func mistakes(skillID: Int64? = nil, conceptID: Int64? = nil,
                         category: MistakeCategory? = nil,
                         includeDismissed: Bool = false,
                         limit: Int = 200) async throws -> [Mistake] {
        let categoryValue = category?.rawValue
        return try await database.read { db in
            var sql = "SELECT * FROM mistake WHERE 1 = 1"
            var arguments = StatementArguments()
            if let skillID { sql += " AND skill_id = ?"; arguments += [skillID] }
            if let conceptID { sql += " AND concept_id = ?"; arguments += [conceptID] }
            if let categoryValue { sql += " AND category = ?"; arguments += [categoryValue] }
            if !includeDismissed { sql += " AND dismissed_at IS NULL" }
            sql += " ORDER BY created_at DESC LIMIT ?"
            arguments += [limit]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map(Self.mistake)
        }
    }

    /// The most recent summaries for a concept, for `generate_session_items`' THEY GET WRONG
    /// block. Deliberately strings: the generator needs what was got wrong, not the taxonomy.
    public func recentSummaries(conceptID: Int64, limit: Int = 5) async throws -> [String] {
        try await database.read { db in
            try String.fetchAll(db, sql: """
                SELECT summary FROM mistake
                 WHERE concept_id = ? AND dismissed_at IS NULL
                 ORDER BY created_at DESC LIMIT ?
                """, arguments: [conceptID, limit])
        }
    }

    /// Mistakes ready to be clustered: undismissed, unassigned, with the text to compare.
    public func unclustered(skillID: Int64? = nil,
                            limit: Int = 500) async throws -> [Mistake] {
        try await database.read { db in
            var sql = """
                SELECT * FROM mistake
                 WHERE pattern_id IS NULL AND dismissed_at IS NULL
                """
            var arguments = StatementArguments()
            if let skillID { sql += " AND skill_id = ?"; arguments += [skillID] }
            sql += " ORDER BY created_at DESC LIMIT ?"
            arguments += [limit]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map(Self.mistake)
        }
    }

    /// Wrong answers with no mistake row against them, since a cutoff.
    ///
    /// The count S08 needs to avoid reading as a complete record: `MistakeClassifier`
    /// declines rather than guessing, so the ledger is systematically shorter than the list
    /// of wrong answers.
    ///
    /// Counted from `attempt` rather than inferred from a difference of totals — an attempt
    /// can lose its mistake to a dismissal, and dismissing something is not the same as
    /// never having been able to categorise it.
    public func unclassifiedCount(skillID: Int64? = nil, since: Timestamp) async throws -> Int {
        try await database.read { db in
            var sql = """
                SELECT COUNT(*) FROM attempt a
                  JOIN item i ON i.id = a.item_id
                 WHERE a.is_correct = 0 AND a.created_at >= ?
                   AND NOT EXISTS (SELECT 1 FROM mistake m WHERE m.attempt_id = a.id)
                """
            var arguments: StatementArguments = [since.millis]
            if let skillID { sql += " AND i.skill_id = ?"; arguments += [skillID] }
            return try Int.fetchOne(db, sql: sql, arguments: arguments) ?? 0
        }
    }

    // MARK: - Patterns

    /// Stores a cluster as a pattern and attaches its members.
    ///
    /// `occurrences` is written from the membership rather than incremented, so re-running
    /// clustering over the same mistakes converges instead of inflating — a counter that
    /// only goes up would make every pattern look like it were getting worse.
    @discardableResult
    public func upsertPattern(_ pattern: MistakePattern,
                              memberIDs: [Int64]) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        return try await database.write { db -> Int64 in
            let patternID: Int64
            if let existing = try Int64.fetchOne(
                db, sql: "SELECT id FROM mistake_pattern WHERE uuid = ?",
                arguments: [pattern.uuid.uuidString]) {
                patternID = existing
                try db.execute(sql: """
                    UPDATE mistake_pattern
                       SET label = ?, description_md = ?, category = ?, last_seen_at = ?,
                           trend = ?, trend_n = ?, updated_at = ?
                     WHERE id = ?
                    """, arguments: [pattern.label, pattern.description,
                                     pattern.category.rawValue, pattern.lastSeenAt.millis,
                                     pattern.trend.rawValue, pattern.trendSampleSize,
                                     now, patternID])
            } else {
                try db.execute(sql: """
                    INSERT INTO mistake_pattern (uuid, skill_id, label, description_md,
                                                 category, occurrences, first_seen_at,
                                                 last_seen_at, trend, trend_n,
                                                 created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, 0, ?, ?, ?, ?, ?, ?)
                    """, arguments: [pattern.uuid.uuidString, pattern.skillID, pattern.label,
                                     pattern.description, pattern.category.rawValue,
                                     pattern.firstSeenAt.millis, pattern.lastSeenAt.millis,
                                     pattern.trend.rawValue, pattern.trendSampleSize,
                                     now, now])
                patternID = db.lastInsertedRowID
            }

            for memberID in memberIDs {
                try db.execute(sql: "UPDATE mistake SET pattern_id = ? WHERE id = ?",
                               arguments: [patternID, memberID])
            }
            try db.execute(sql: """
                UPDATE mistake_pattern
                   SET occurrences = (SELECT COUNT(*) FROM mistake
                                       WHERE pattern_id = ? AND dismissed_at IS NULL)
                 WHERE id = ?
                """, arguments: [patternID, patternID])
            return patternID
        }
    }

    /// One pattern by id, for S09.
    public func pattern(id: Int64) async throws -> MistakePattern? {
        try await patterns(includeResolved: true).first { $0.id == id }
    }

    /// The mistakes that make up a pattern, newest first.
    ///
    /// Includes dismissed ones behind a flag: a dismissed mistake still happened, and a
    /// pattern's history reading differently depending on what you have since hidden would
    /// make the occurrence count impossible to reconcile with the list under it.
    public func mistakes(patternID: Int64, includeDismissed: Bool = false,
                         limit: Int = 100) async throws -> [Mistake] {
        try await database.read { db in
            var sql = "SELECT * FROM mistake WHERE pattern_id = ?"
            var arguments: StatementArguments = [patternID]
            if !includeDismissed { sql += " AND dismissed_at IS NULL" }
            sql += " ORDER BY created_at DESC LIMIT ?"
            arguments += [limit]
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map(Self.mistake)
        }
    }

    public func patterns(skillID: Int64? = nil,
                         includeResolved: Bool = false) async throws -> [MistakePattern] {
        try await database.read { db in
            var sql = "SELECT * FROM mistake_pattern WHERE 1 = 1"
            var arguments = StatementArguments()
            if let skillID { sql += " AND skill_id = ?"; arguments += [skillID] }
            if !includeResolved { sql += " AND resolved_at IS NULL" }
            sql += " ORDER BY last_seen_at DESC"
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map {
                MistakePattern(
                    id: $0["id"], uuid: UUID(uuidString: $0["uuid"]) ?? UUID(),
                    skillID: $0["skill_id"], label: $0["label"],
                    description: $0["description_md"],
                    category: MistakeCategory(rawValue: $0["category"]) ?? .conceptual,
                    occurrences: $0["occurrences"],
                    firstSeenAt: Timestamp(millis: $0["first_seen_at"]),
                    lastSeenAt: Timestamp(millis: $0["last_seen_at"]),
                    trend: MistakePattern.Trend(rawValue: $0["trend"]) ?? .unknown,
                    trendSampleSize: $0["trend_n"],
                    resolvedAt: ($0["resolved_at"] as Int64?).map(Timestamp.init(millis:)))
            }
        }
    }

    // MARK: - The learner model

    /// Writes a trait together with the evidence for it, in one transaction (`FR-LMD-02`).
    ///
    /// There is deliberately no trait-only insert. Evidence is not an optional extra to a
    /// belief about someone — it is what distinguishes a learner model from a horoscope.
    @discardableResult
    public func upsertTrait(_ trait: LearnerTrait,
                            evidence: TraitEvidence) async throws -> Int64 {
        let now = Timestamp(clock.now).millis
        let value = String(decoding: try JSONEncoder().encode(trait.value), as: UTF8.self)

        return try await database.write { db -> Int64 in
            let traitID: Int64
            if let existing = try Int64.fetchOne(db, sql: """
                SELECT id FROM learner_trait WHERE key = ? AND scope = ?
                """, arguments: [trait.key, trait.scope]) {
                traitID = existing
                try db.execute(sql: """
                    UPDATE learner_trait
                       SET value_json = ?, confidence = ?, evidence_n = evidence_n + 1,
                           source = ?, pinned = ?, updated_at = ?, deleted_at = NULL
                     WHERE id = ?
                    """, arguments: [value, trait.confidence, trait.source.rawValue,
                                     trait.isPinned ? 1 : 0, now, traitID])
            } else {
                try db.execute(sql: """
                    INSERT INTO learner_trait (key, scope, value_json, confidence, evidence_n,
                                               source, pinned, first_seen_at, updated_at)
                    VALUES (?, ?, ?, ?, 1, ?, ?, ?, ?)
                    """, arguments: [trait.key, trait.scope, value, trait.confidence,
                                     trait.source.rawValue, trait.isPinned ? 1 : 0,
                                     now, now])
                traitID = db.lastInsertedRowID
            }

            try db.execute(sql: """
                INSERT INTO trait_evidence (trait_id, event_id, note, delta, at)
                VALUES (?, ?, ?, ?, ?)
                """, arguments: [traitID, evidence.eventID, evidence.note, evidence.delta,
                                 now])
            return traitID
        }
    }

    /// A single piece of the record for why the app believes something.
    public struct TraitEvidence: Sendable, Equatable {
        public var eventID: Int64?
        public var note: String
        /// Its contribution to the value, so the history reads as a sum rather than a list
        /// of assertions.
        public var delta: Double

        public init(eventID: Int64? = nil, note: String, delta: Double) {
            self.eventID = eventID; self.note = note; self.delta = delta
        }
    }

    public func traits(scope: String? = nil) async throws -> [LearnerTrait] {
        try await database.read { db in
            var sql = "SELECT * FROM learner_trait WHERE deleted_at IS NULL"
            var arguments = StatementArguments()
            if let scope { sql += " AND scope = ?"; arguments += [scope] }
            sql += " ORDER BY confidence DESC, updated_at DESC"
            return try Row.fetchAll(db, sql: sql, arguments: arguments).map {
                LearnerTrait(
                    id: $0["id"], key: $0["key"], scope: $0["scope"],
                    value: (try? JSONDecoder().decode(
                        JSONValue.self,
                        from: Data(($0["value_json"] as String).utf8))) ?? .null,
                    confidence: $0["confidence"], evidenceCount: $0["evidence_n"],
                    source: LearnerTrait.Source(rawValue: $0["source"]) ?? .inferred,
                    isPinned: ($0["pinned"] as Int) == 1,
                    firstSeenAt: Timestamp(millis: $0["first_seen_at"]),
                    updatedAt: Timestamp(millis: $0["updated_at"]))
            }
        }
    }

    /// Why the app believes a trait, newest first.
    public func evidence(traitID: Int64, limit: Int = 20) async throws -> [TraitEvidence] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT event_id, note, delta FROM trait_evidence
                 WHERE trait_id = ? ORDER BY at DESC LIMIT ?
                """, arguments: [traitID, limit]).map {
                TraitEvidence(eventID: $0["event_id"], note: $0["note"], delta: $0["delta"])
            }
        }
    }

    /// Forgetting something the app believed. Soft, and undoable.
    public func forgetTrait(traitID: Int64) async throws {
        try await undo.perform(label: "Forget trait") { scope, _ in
            try scope.softDelete("learner_trait", id: traitID)
        }
    }

    // MARK: -

    private static func mistake(_ row: Row) -> Mistake {
        Mistake(id: row["id"], uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
                attemptID: row["attempt_id"], conceptID: row["concept_id"],
                skillID: row["skill_id"],
                category: MistakeCategory(rawValue: row["category"]) ?? .conceptual,
                subtype: row["subtype"], summary: row["summary"],
                why: row["why_md"], fix: row["fix_md"], severity: row["severity"],
                classifiedBy: row["classified_by"],
                userOverride: (row["user_override"] as Int) == 1,
                patternID: row["pattern_id"],
                dismissedAt: (row["dismissed_at"] as Int64?).map(Timestamp.init(millis:)),
                createdAt: Timestamp(millis: row["created_at"]))
    }
}
