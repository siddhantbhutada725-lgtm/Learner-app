import Foundation
import GRDB
import CryptoKit
import LearningCore
import OSLog

/// The item pool: storing generated items, and choosing which one to ask next.
///
/// Two rules here are easy to get wrong and expensive afterwards. **Generation is
/// idempotent** — a retry after a timeout must not silently double the pool (`FR-ITM-10`) —
/// and **selection respects the no-repeat window**, because the fastest way to make a
/// learner stop trusting the app is to ask them the same question twice in a week and call
/// it practice.
public actor ItemRepository {
    private let database: AppDatabase
    private let undo: UndoCoordinator
    private let clock: any Clock
    private let policy: SessionPolicy
    private let logger = Logger(subsystem: "com.sidhant.praxis", category: "items")

    public init(database: AppDatabase, undo: UndoCoordinator, clock: any Clock,
                policy: SessionPolicy = SessionPolicy()) {
        self.database = database
        self.undo = undo
        self.clock = clock
        self.policy = policy
    }

    /// An item with everything needed to present and grade it.
    public struct Loaded: Sendable, Identifiable {
        public var id: Int64 { item.id }
        public var item: Item
        public var options: [ItemOption]
        public var tests: [ItemTest]
        public var conceptIDs: [Int64]

        /// Tests the learner may see before submitting. Hidden ones still run.
        public var visibleTests: [ItemTest] { tests.filter { !$0.isHidden } }

        public init(item: Item, options: [ItemOption] = [], tests: [ItemTest] = [],
                    conceptIDs: [Int64] = []) {
            self.item = item; self.options = options
            self.tests = tests; self.conceptIDs = conceptIDs
        }
    }

    /// What to store for a newly generated item.
    public struct Draft: Sendable {
        public var item: Item
        public var options: [ItemOption]
        public var tests: [ItemTest]
        public var conceptIDs: [Int64]

        public init(item: Item, options: [ItemOption] = [], tests: [ItemTest] = [],
                    conceptIDs: [Int64] = []) {
            self.item = item; self.options = options; self.tests = tests
            self.conceptIDs = conceptIDs
        }
    }

    // MARK: - Writing

    /// Stores generated items, skipping any that already exist.
    ///
    /// Returns the ids of the items that were actually new. Duplicates are detected two
    /// ways, because they arrive two ways: `gen_seed` catches a retry of the same request,
    /// and `content_hash` catches two different requests that happened to produce the same
    /// question — which is common when the pool for one concept is topped up repeatedly.
    @discardableResult
    public func insert(_ drafts: [Draft]) async throws -> [Int64] {
        guard !drafts.isEmpty else { return [] }
        let now = Timestamp(clock.now).millis

        return try await database.write { db in
            var inserted: [Int64] = []

            for draft in drafts {
                let hash = draft.item.contentHash.isEmpty
                    ? Self.contentHash(prompt: draft.item.prompt,
                                       options: draft.options.map(\.body))
                    : draft.item.contentHash

                if let seed = draft.item.generationSeed,
                   try Bool.fetchOne(db, sql: "SELECT 1 FROM item WHERE gen_seed = ?",
                                     arguments: [seed]) == true {
                    continue
                }
                if try Bool.fetchOne(db, sql: """
                    SELECT 1 FROM item WHERE content_hash = ? AND deleted_at IS NULL
                    """, arguments: [hash]) == true {
                    continue
                }

                try db.execute(sql: """
                    INSERT INTO item (uuid, skill_id, kind, difficulty_band, elo_rating,
                                      elo_n, prompt_md, answer_md, explanation_md, language,
                                      starter_code, time_limit_sec, origin, model_id,
                                      prompt_version, gen_seed, verification, content_hash,
                                      created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """, arguments: [
                        draft.item.uuid.uuidString, draft.item.skillID,
                        draft.item.kind.rawValue, draft.item.difficulty.rawValue,
                        draft.item.eloRating, draft.item.eloN, draft.item.prompt,
                        draft.item.answer, draft.item.explanation, draft.item.language,
                        draft.item.starterCode, draft.item.timeLimitSeconds,
                        draft.item.origin.rawValue, draft.item.modelID,
                        draft.item.promptVersion, draft.item.generationSeed,
                        draft.item.verification.rawValue, hash, now, now])
                let itemID = db.lastInsertedRowID

                for option in draft.options {
                    try db.execute(sql: """
                        INSERT INTO item_option (item_id, sort_order, body_md, is_correct, rationale)
                        VALUES (?, ?, ?, ?, ?)
                        """, arguments: [itemID, option.sortOrder, option.body,
                                         option.isCorrect ? 1 : 0, option.rationale])
                }
                for test in draft.tests {
                    try db.execute(sql: """
                        INSERT INTO item_test (item_id, sort_order, input, expected,
                                               is_hidden, timeout_ms)
                        VALUES (?, ?, ?, ?, ?, ?)
                        """, arguments: [itemID, test.sortOrder, test.input, test.expected,
                                         test.isHidden ? 1 : 0, test.timeoutMS])
                }
                for conceptID in draft.conceptIDs {
                    try db.execute(sql: """
                        INSERT OR IGNORE INTO item_concept (item_id, concept_id) VALUES (?, ?)
                        """, arguments: [itemID, conceptID])
                }
                inserted.append(itemID)
            }
            return inserted
        }
    }

    public func setVerification(_ status: VerificationStatus, itemID: Int64,
                                notes: String? = nil) async throws {
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: """
                UPDATE item SET verification = ?, verified_at = ?, verify_notes = ?,
                                updated_at = ?
                 WHERE id = ?
                """, arguments: [status.rawValue, now, notes, now, itemID])
        }
    }

    public func updateRating(itemID: Int64, rating: Double, attempts: Int) async throws {
        let now = Timestamp(clock.now).millis
        try await database.write { db in
            try db.execute(sql: """
                UPDATE item SET elo_rating = ?, elo_n = ?, updated_at = ? WHERE id = ?
                """, arguments: [rating, attempts, now, itemID])
        }
    }

    // MARK: - Selection

    /// The best available item for a planned slot, or `nil` when the pool is thin.
    ///
    /// Ordering is deliberate: a verified item always beats an unverified one, then closest
    /// to the target rating, then least-shown. Sorting on rating first would let a
    /// perfectly-targeted unverified item outrank a slightly-off verified one, and
    /// unverified items cannot move mastery (`FR-ITM-05`) — so the session would feel
    /// productive while measuring nothing.
    public func select(for planned: PlannedItem, skillID: Int64,
                       excluding excludedIDs: Set<Int64> = [],
                       allowUnverified: Bool = true) async throws -> Loaded? {
        let cutoff = Timestamp(clock.now.addingTimeInterval(-policy.noRepeatSeconds)).millis

        let itemID = try await database.read { db -> Int64? in
            let rows = try Row.fetchAll(db, sql: """
                SELECT i.id, i.elo_rating, i.verification, i.times_shown, i.last_shown_at
                  FROM item i
                  JOIN item_concept ic ON ic.item_id = i.id
                 WHERE ic.concept_id = ?
                   AND i.skill_id = ?
                   AND i.deleted_at IS NULL
                   AND i.verification != 'rejected'
                   AND (i.last_shown_at IS NULL OR i.last_shown_at < ?)
                """, arguments: [planned.conceptID, skillID, cutoff])

            let candidates = rows.compactMap { row -> (id: Int64, rank: Int, delta: Double,
                                                       shown: Int)? in
                let id: Int64 = row["id"]
                guard !excludedIDs.contains(id) else { return nil }
                let status = VerificationStatus(rawValue: row["verification"]) ?? .unverified
                guard allowUnverified || status.contributesToMastery else { return nil }

                return (id: id,
                        // Verified first, as a bucket — not blended into the distance.
                        rank: status.contributesToMastery ? 0 : 1,
                        delta: abs((row["elo_rating"] as Double) - planned.targetRating),
                        shown: row["times_shown"])
            }

            return candidates.min {
                ($0.rank, $0.delta, $0.shown, $0.id) < ($1.rank, $1.delta, $1.shown, $1.id)
            }?.id
        }

        guard let itemID else { return nil }
        return try await load(id: itemID)
    }

    public func load(id: Int64) async throws -> Loaded? {
        try await database.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT * FROM item WHERE id = ? AND deleted_at IS NULL
                """, arguments: [id]) else { return nil }

            let options = try Row.fetchAll(db, sql: """
                SELECT * FROM item_option WHERE item_id = ? ORDER BY sort_order
                """, arguments: [id]).map(Self.decodeOption)
            let tests = try Row.fetchAll(db, sql: """
                SELECT * FROM item_test WHERE item_id = ? ORDER BY sort_order
                """, arguments: [id]).map(Self.decodeTest)
            let concepts = try Int64.fetchAll(db, sql: """
                SELECT concept_id FROM item_concept WHERE item_id = ?
                """, arguments: [id])

            return Loaded(item: Self.decodeItem(row), options: options, tests: tests,
                          conceptIDs: concepts)
        }
    }

    /// How many usable items exist for a concept at a band — what `UF-04` checks before a
    /// session starts, to decide whether to enqueue background generation.
    public func poolDepth(conceptID: Int64, band: DifficultyBand,
                          verifiedOnly: Bool = false) async throws -> Int {
        let cutoff = Timestamp(clock.now.addingTimeInterval(-policy.noRepeatSeconds)).millis
        return try await database.read { db in
            let verification = verifiedOnly
                ? "AND i.verification IN ('cross_model','executed','user_confirmed')"
                : "AND i.verification != 'rejected'"
            return try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM item i
                  JOIN item_concept ic ON ic.item_id = i.id
                 WHERE ic.concept_id = ? AND i.difficulty_band = ?
                   AND i.deleted_at IS NULL \(verification)
                   AND (i.last_shown_at IS NULL OR i.last_shown_at < ?)
                """, arguments: [conceptID, band.rawValue, cutoff]) ?? 0
        }
    }

    /// How many items `select` could actually return for a concept right now.
    ///
    /// Band-agnostic, unlike `poolDepth`, and that is the point: selection picks the item
    /// nearest the target rating rather than filtering by band, and the target moves during
    /// a session as difficulty adapts. Counting one band would report a healthy pool while
    /// the session ran dry, or generate a batch that was never needed.
    public func availableCount(conceptID: Int64, skillID: Int64) async throws -> Int {
        let cutoff = Timestamp(clock.now.addingTimeInterval(-policy.noRepeatSeconds)).millis
        return try await database.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM item i
                  JOIN item_concept ic ON ic.item_id = i.id
                 WHERE ic.concept_id = ? AND i.skill_id = ?
                   AND i.deleted_at IS NULL AND i.verification != 'rejected'
                   AND (i.last_shown_at IS NULL OR i.last_shown_at < ?)
                """, arguments: [conceptID, skillID, cutoff]) ?? 0
        }
    }

    /// Question stems already in the pool for a concept, newest first.
    ///
    /// Fed back to the generator as its `avoid` list so a top-up writes genuinely new
    /// questions rather than rephrasing what is already there.
    public func existingPrompts(conceptID: Int64, limit: Int = 12) async throws -> [String] {
        try await database.read { db in
            try String.fetchAll(db, sql: """
                SELECT i.prompt_md FROM item i
                  JOIN item_concept ic ON ic.item_id = i.id
                 WHERE ic.concept_id = ? AND i.deleted_at IS NULL
                 ORDER BY i.created_at DESC LIMIT ?
                """, arguments: [conceptID, limit])
        }
    }

    /// Concepts the learner actually answered something on, in one session.
    ///
    /// Read from `attempt`, not derived from the plan. A plan is an *intention*: items are
    /// interleaved across concepts and a thin pool means slots get skipped, so "the first N
    /// planned items" names neither the items answered nor the concepts they belonged to.
    /// Two callers got that wrong — the recap credited concepts the session never reached,
    /// and card generation wrote cards for material the learner had not met.
    public func conceptIDs(attemptedIn sessionID: Int64) async throws -> Set<Int64> {
        try await database.read { db in
            Set(try Int64.fetchAll(db, sql: """
                SELECT DISTINCT ic.concept_id
                  FROM attempt a
                  JOIN item_concept ic ON ic.item_id = a.item_id
                 WHERE a.session_id = ?
                """, arguments: [sessionID]))
        }
    }

    /// Items awaiting verification, oldest first. Drives the background verify queue.
    public func needingVerification(skillID: Int64, limit: Int = 20) async throws -> [Item] {
        try await database.read { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM item
                 WHERE skill_id = ? AND deleted_at IS NULL
                   AND verification IN ('unverified','self_consistent')
                 ORDER BY created_at LIMIT ?
                """, arguments: [skillID, limit]).map(Self.decodeItem)
        }
    }

    public func delete(itemID: Int64) async throws {
        try await undo.perform(label: "Delete item") { scope, _ in
            try scope.softDelete("item", id: itemID)
        }
    }

    // MARK: - Hashing

    /// Content identity: the prompt plus the option bodies, normalised.
    ///
    /// Options are included because two MCQs can share a stem and differ entirely in what
    /// they test, and sorted because option order is presentation, not identity.
    public static func contentHash(prompt: String, options: [String]) -> String {
        let normalised = ([prompt] + options.sorted())
            .map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\u{1}")
        return SHA256.hash(data: Data(normalised.utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Decoding

    private static func decodeItem(_ row: Row) -> Item {
        Item(id: row["id"],
             uuid: UUID(uuidString: row["uuid"]) ?? UUID(),
             skillID: row["skill_id"],
             kind: ItemKind(rawValue: row["kind"]) ?? .mcq,
             difficulty: DifficultyBand(rawValue: row["difficulty_band"]) ?? .medium,
             eloRating: row["elo_rating"],
             eloN: row["elo_n"],
             prompt: row["prompt_md"],
             answer: row["answer_md"],
             explanation: row["explanation_md"],
             language: row["language"],
             starterCode: row["starter_code"],
             timeLimitSeconds: row["time_limit_sec"],
             origin: Origin(rawValue: row["origin"]) ?? .ai,
             modelID: row["model_id"],
             promptVersion: row["prompt_version"],
             generationSeed: row["gen_seed"],
             verification: VerificationStatus(rawValue: row["verification"]) ?? .unverified,
             timesShown: row["times_shown"],
             lastShownAt: (row["last_shown_at"] as Int64?).map(Timestamp.init(millis:)),
             contentHash: row["content_hash"])
    }

    private static func decodeOption(_ row: Row) -> ItemOption {
        ItemOption(id: row["id"], sortOrder: row["sort_order"], body: row["body_md"],
                   isCorrect: (row["is_correct"] as Int) == 1, rationale: row["rationale"])
    }

    private static func decodeTest(_ row: Row) -> ItemTest {
        ItemTest(id: row["id"], sortOrder: row["sort_order"], input: row["input"],
                 expected: row["expected"], isHidden: (row["is_hidden"] as Int) == 1,
                 timeoutMS: row["timeout_ms"])
    }
}
