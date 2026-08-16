import Foundation
import GRDB
import LearningCore
import OSLog

/// Cards and their review history.
///
/// The ordering rule that matters here is the same one the session obeys: **a review is
/// durable before the UI advances.** A rating is the user's work — it took them the time to
/// recall the thing — and it is also the only input FSRS parameter optimisation will ever
/// have (`FR-SRS-07`, `FR-SRS-08`). Losing one costs a fact about the learner that cannot be
/// reconstructed from anything else, which is why `record` uses `writeDurable` and the card's
/// projected state rides in the same transaction.
public actor CardRepository {
    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let events: SQLiteEventJournal
    private let clock: any Clock
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "cards")

    public init(database: AppDatabase, undo: UndoCoordinator, events: SQLiteEventJournal,
                clock: any Clock) {
        self.database = database
        self.undo = undo
        self.events = events
        self.clock = clock
    }

    // MARK: - Types

    public struct Card: Sendable, Identifiable, Equatable {
        public var id: Int64
        public var uuid: UUID
        public var conceptID: Int64?
        public var itemID: Int64?
        public var kind: Kind
        public var front: String
        public var back: String
        public var origin: Origin
        /// `nil` until the user has seen and accepted it (`FR-SRS-06`).
        public var approvedAt: Timestamp?
        public var isSuspended: Bool
        public var memory: FSRS.Memory

        public var isApproved: Bool { approvedAt != nil }

        public init(id: Int64 = 0, uuid: UUID = UUID(), conceptID: Int64? = nil,
                    itemID: Int64? = nil, kind: Kind = .qa, front: String, back: String,
                    origin: Origin = .ai, approvedAt: Timestamp? = nil,
                    isSuspended: Bool = false, memory: FSRS.Memory = FSRS.Memory()) {
            self.id = id; self.uuid = uuid; self.conceptID = conceptID; self.itemID = itemID
            self.kind = kind; self.front = front; self.back = back; self.origin = origin
            self.approvedAt = approvedAt; self.isSuspended = isSuspended; self.memory = memory
        }
    }

    public enum Kind: String, Sendable, CaseIterable {
        case qa, cloze
        case itemRef = "item_ref"
    }

    // MARK: - Writing

    /// Stores new cards, awaiting approval.
    ///
    /// Deliberately *not* approved on insert. A generated card that is subtly wrong and
    /// enters the schedule unseen is reviewed on an expanding interval for months, teaching
    /// the wrong thing more durably the longer it survives — the one failure mode where the
    /// scheduler working correctly makes the damage worse.
    @discardableResult
    public func insert(_ cards: [Card]) async throws -> [Int64] {
        guard !cards.isEmpty else { return [] }
        let now = Timestamp(clock.now).millis

        return try await database.write { db in
            var ids: [Int64] = []
            for card in cards {
                // Two cards with the same front for the same concept are the same card, and
                // a review queue that asks the same question twice in a sitting is the
                // fastest way to make the whole thing feel broken.
                let duplicate = try Bool.fetchOne(db, sql: """
                    SELECT 1 FROM card
                     WHERE front_md = ? AND deleted_at IS NULL
                       AND (concept_id IS ? OR (concept_id IS NULL AND ? IS NULL))
                    """, arguments: [card.front, card.conceptID, card.conceptID])
                if duplicate == true { continue }

                try db.execute(sql: """
                    INSERT INTO card (uuid, concept_id, item_id, kind, front_md, back_md,
                                      origin, approved_at, suspended, fsrs_state, fsrs_step,
                                      stability, difficulty, due_at, last_review_at,
                                      scheduled_days, reps, lapses, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        card.uuid.uuidString, card.conceptID, card.itemID, card.kind.rawValue,
                        card.front, card.back, card.origin.rawValue, card.approvedAt?.millis,
                        card.isSuspended ? 1 : 0, card.memory.state.rawValue,
                        card.memory.step, card.memory.stability ?? 0,
                        card.memory.difficulty ?? 0, card.memory.due.map(Timestamp.init).map(\.millis),
                        card.memory.lastReview.map(Timestamp.init).map(\.millis),
                        0, card.memory.reps, card.memory.lapses, now, now])
                ids.append(db.lastInsertedRowID)
            }
            return ids
        }
    }

    /// `FR-SRS-06`. Lets a card into the schedule.
    ///
    /// Approval is when a card first becomes due — immediately, so it enters the learning
    /// steps at the next review rather than sitting invisible until something else touches
    /// it.
    public func approve(cardIDs: [Int64]) async throws {
        guard !cardIDs.isEmpty else { return }
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            let list = cardIDs.map(String.init).joined(separator: ",")
            try db.execute(sql: """
                UPDATE card SET approved_at = ?, due_at = COALESCE(due_at, ?), updated_at = ?
                 WHERE id IN (\(list)) AND approved_at IS NULL
                """, arguments: [now, now, now])
        }
        await events.append(DomainEvent(at: Timestamp(clock.now), kind: .cardCreated,
                                        payload: ["approved": .int(Int64(cardIDs.count))]))
    }

    /// Records a review and updates the card, in one durable transaction.
    ///
    /// Both halves together on purpose. The log is the record and the card is a projection of
    /// it, so a crash that persisted one without the other would leave a card whose state
    /// disagrees with its own history — recoverable, but only by a rebuild nobody would know
    /// to run.
    public func record(_ review: FSRS.Review, cardID: Int64, sessionID: Int64?,
                       durationMS: Int) async throws {
        let now = Timestamp(clock.now).millis
        let memory = review.memory

        try await database.writeDurable { db in
            try db.execute(sql: """
                INSERT INTO review (card_id, session_id, reviewed_at, rating, duration_ms,
                                    state_before, stability_before, difficulty_before,
                                    elapsed_days, stability_after, difficulty_after,
                                    scheduled_days, retrievability)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [
                    cardID, sessionID, memory.lastReview.map(Timestamp.init)?.millis ?? now,
                    review.rating.rawValue, durationMS,
                    review.stateBefore.rawValue, review.stabilityBefore,
                    review.difficultyBefore, review.elapsedDays,
                    memory.stability ?? 0, memory.difficulty ?? 0,
                    review.scheduledDays, review.retrievability])

            try db.execute(sql: """
                UPDATE card SET fsrs_state = ?, fsrs_step = ?, stability = ?, difficulty = ?,
                                due_at = ?, last_review_at = ?, scheduled_days = ?,
                                reps = ?, lapses = ?, updated_at = ?
                 WHERE id = ?
                """, arguments: [
                    memory.state.rawValue, memory.step, memory.stability ?? 0,
                    memory.difficulty ?? 0, memory.due.map(Timestamp.init)?.millis,
                    memory.lastReview.map(Timestamp.init)?.millis, review.scheduledDays,
                    memory.reps, memory.lapses, now, cardID])
        }
    }

    /// `FR-SRS-05`. Marks a card a leech so the queue routes it to re-teaching.
    public func markLeech(cardID: Int64, isLeech: Bool = true) async throws {
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: "UPDATE card SET is_leech = ?, updated_at = ? WHERE id = ?",
                           arguments: [isLeech ? 1 : 0, now, cardID])
        }
    }

    public func setSuspended(_ suspended: Bool, cardID: Int64) async throws {
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: "UPDATE card SET suspended = ?, updated_at = ? WHERE id = ?",
                           arguments: [suspended ? 1 : 0, now, cardID])
        }
    }

    /// Soft delete through the undo coordinator, like every destructive action.
    public func delete(cardID: Int64) async throws {
        try await undo.perform(label: "Delete card") { scope, _ in
            try scope.softDelete("card", id: cardID)
        }
    }

    // MARK: - Reading

    /// Everything the scheduler needs, for one skill or all of them.
    ///
    /// Returns `ReviewQueue.Entry` rather than whole cards because the queue only needs five
    /// numbers per card, and a due-count on Today should not deserialise every front and back
    /// in the collection to produce one integer.
    public func scheduleEntries(skillID: Int64? = nil) async throws -> [ReviewQueue.Entry] {
        try await database.read { db in
            let filter = skillID == nil ? "" : "AND c.skill_id = ?"
            let arguments: StatementArguments = skillID.map { [$0] } ?? []
            return try Row.fetchAll(db, sql: """
                SELECT k.id, k.concept_id, k.due_at, k.stability, k.lapses,
                       k.is_leech, k.suspended
                  FROM card k
                  LEFT JOIN concept c ON c.id = k.concept_id
                 WHERE k.deleted_at IS NULL AND k.approved_at IS NOT NULL \(filter)
                """, arguments: arguments).map { row in
                ReviewQueue.Entry(
                    id: row["id"],
                    conceptID: row["concept_id"],
                    // A card with no due date has never been scheduled; treat it as due now
                    // so it enters the learning steps rather than disappearing.
                    due: (row["due_at"] as Int64?).map { Timestamp(millis: $0).date }
                        ?? Date(timeIntervalSince1970: 0),
                    stability: row["stability"],
                    lapses: row["lapses"],
                    isLeech: (row["is_leech"] as Int) == 1,
                    isSuspended: (row["suspended"] as Int) == 1)
            }
        }
    }

    public func cards(ids: [Int64]) async throws -> [Card] {
        guard !ids.isEmpty else { return [] }
        let list = ids.map(String.init).joined(separator: ",")
        return try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM card WHERE id IN (\(list)) AND deleted_at IS NULL
                """).map(Self.decode)
        }
    }

    /// Cards awaiting the user's approval, oldest first (`FR-SRS-06`).
    public func pendingApproval(limit: Int = 50) async throws -> [Card] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM card
                 WHERE approved_at IS NULL AND deleted_at IS NULL
                 ORDER BY created_at, id LIMIT ?
                """, arguments: [limit]).map(Self.decode)
        }
    }

    /// The learner's own median review time, for estimating how long a queue will take.
    ///
    /// Median rather than mean: one card left open while someone answered the door would
    /// drag a mean into uselessness, and the estimate on Today is the number that decides
    /// whether they start at all. `nil` until there is enough history to be worth using —
    /// a median of three reviews is not a fact about anyone.
    public func medianReviewSeconds(minimumSamples: Int = 20) async throws -> Double? {
        try await database.read { db in
            let durations = try Int.fetchAll(db, sql: """
                SELECT duration_ms FROM review
                 WHERE duration_ms > 0 ORDER BY reviewed_at DESC LIMIT 200
                """)
            guard durations.count >= minimumSamples else { return nil }
            let sorted = durations.sorted()
            return Double(sorted[sorted.count / 2]) / 1000
        }
    }

    /// How many reviews exist. The gate for parameter optimisation (`FR-SRS-08`).
    public func reviewCount() async throws -> Int {
        try await database.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM review") ?? 0
        }
    }

    // MARK: - Decoding

    private static func decode(_ row: Row) -> Card {
        Card(id: row["id"],
             uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
             conceptID: row["concept_id"],
             itemID: row["item_id"],
             kind: Kind(rawValue: row["kind"]) ?? .qa,
             front: row["front_md"],
             back: row["back_md"],
             origin: Origin(rawValue: row["origin"]) ?? .ai,
             approvedAt: (row["approved_at"] as Int64?).map(Timestamp.init(millis:)),
             isSuspended: (row["suspended"] as Int) == 1,
             memory: FSRS.Memory(
                state: FSRS.State(rawValue: row["fsrs_state"]) ?? .new,
                step: row["fsrs_step"],
                // Zero means "never reviewed" in the column and `nil` in the model — the
                // distinction matters, because a stability of zero would make the
                // retrievability formula divide by zero rather than take the first-review
                // branch.
                stability: (row["stability"] as Double) > 0 ? row["stability"] : nil,
                difficulty: (row["difficulty"] as Double) > 0 ? row["difficulty"] : nil,
                due: (row["due_at"] as Int64?).map { Timestamp(millis: $0).date },
                lastReview: (row["last_review_at"] as Int64?).map { Timestamp(millis: $0).date },
                reps: row["reps"],
                lapses: row["lapses"]))
    }
}
