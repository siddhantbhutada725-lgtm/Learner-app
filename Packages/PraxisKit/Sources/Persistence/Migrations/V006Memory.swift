import Foundation
import GRDB

/// Cards and the review log. `docs/04-data-model.md §4.6`.
///
/// Two tables with very different jobs, and the difference is the point.
///
/// **`card` is a projection.** Its FSRS columns — state, stability, difficulty, due — are
/// denormalised so the scheduler can pick today's queue with one indexed read instead of
/// replaying history. Every one of them is reconstructible from `review`.
///
/// **`review` is the record, and it is the irreplaceable one.** Append-only, never updated,
/// and it stores the *pre-review* state alongside the outcome. That is what makes
/// `FR-SRS-08` possible at all: optimising FSRS parameters against a personal history needs
/// to know what the scheduler believed before each answer, not just what it believed after.
/// A log that stores only the new state can never be replayed under different parameters,
/// and by the time anyone notices, the history that would have been worth optimising is
/// gone. It is second only to attempts in the restore priority (`docs/04 §12`).
enum V006Memory {

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v006_memory") { db in

            try db.execute(sql: """
                CREATE TABLE card (
                    id            INTEGER PRIMARY KEY,
                    uuid          TEXT    NOT NULL UNIQUE,
                    concept_id    INTEGER REFERENCES concept(id) ON DELETE CASCADE,
                    -- Kept when a card was cut from an item, so the two stay connected
                    -- without the card dying if the item is later removed.
                    item_id       INTEGER REFERENCES item(id)    ON DELETE SET NULL,
                    kind          TEXT    NOT NULL DEFAULT 'qa'
                                    CHECK (kind IN ('qa','cloze','item_ref')),
                    front_md      TEXT    NOT NULL,
                    back_md       TEXT    NOT NULL,
                    cloze_json    TEXT CHECK (cloze_json IS NULL OR json_valid(cloze_json)),
                    origin        TEXT    NOT NULL DEFAULT 'ai'
                                    CHECK (origin IN ('ai','user','import')),
                    -- NULL means awaiting the user's approval (FR-SRS-06). A generated card
                    -- must never enter the schedule unseen: a wrong card reviewed on an
                    -- expanding interval teaches the wrong thing for months.
                    approved_at   INTEGER,
                    suspended     INTEGER NOT NULL DEFAULT 0,
                    is_leech      INTEGER NOT NULL DEFAULT 0,

                    -- FSRS state. Denormalised for scheduler speed; fully reconstructible
                    -- from `review`.
                    fsrs_state       INTEGER NOT NULL DEFAULT 0
                                       CHECK (fsrs_state IN (0,1,2,3)),
                    -- Which learning or relearning step. NULL in the review state.
                    fsrs_step        INTEGER,
                    stability        REAL    NOT NULL DEFAULT 0,
                    difficulty       REAL    NOT NULL DEFAULT 0,
                    due_at           INTEGER,
                    last_review_at   INTEGER,
                    scheduled_days   INTEGER NOT NULL DEFAULT 0,
                    reps             INTEGER NOT NULL DEFAULT 0,
                    lapses           INTEGER NOT NULL DEFAULT 0,

                    created_at    INTEGER NOT NULL,
                    updated_at    INTEGER NOT NULL,
                    deleted_at    INTEGER
                )
                """)

            // The one query that runs on every launch: what is due right now. Partial so the
            // index holds only cards that could actually be shown — an unapproved or
            // suspended card is not work, and keeping them out keeps the index small enough
            // to stay in cache as the collection grows (`docs/04 §11`, Q1).
            try db.execute(sql: """
                CREATE INDEX idx_card_due ON card(due_at)
                 WHERE deleted_at IS NULL AND suspended = 0 AND approved_at IS NOT NULL
                """)
            try db.execute(sql: """
                CREATE INDEX idx_card_concept ON card(concept_id) WHERE deleted_at IS NULL
                """)
            // Drives the approval queue (FR-SRS-06), which is otherwise a full scan of every
            // card ever generated.
            try db.execute(sql: """
                CREATE INDEX idx_card_pending ON card(created_at)
                 WHERE approved_at IS NULL AND deleted_at IS NULL
                """)

            // ── The review log ──────────────────────────────────────────────────────────
            // No `updated_at`, no `deleted_at`, and that is deliberate: rows here are never
            // updated and never deleted. `FR-SRS-07`.

            try db.execute(sql: """
                CREATE TABLE review (
                    id               INTEGER PRIMARY KEY,
                    card_id          INTEGER NOT NULL REFERENCES card(id) ON DELETE CASCADE,
                    session_id       INTEGER REFERENCES session(id) ON DELETE SET NULL,
                    reviewed_at      INTEGER NOT NULL,
                    -- 1 again, 2 hard, 3 good, 4 easy.
                    rating           INTEGER NOT NULL CHECK (rating BETWEEN 1 AND 4),
                    duration_ms      INTEGER NOT NULL,

                    -- The scheduler's belief *before* the answer. Without these the log can
                    -- record what happened but never re-derive it under other parameters,
                    -- which is the whole reason the log exists.
                    state_before      INTEGER NOT NULL,
                    stability_before  REAL    NOT NULL,
                    difficulty_before REAL    NOT NULL,
                    elapsed_days      REAL    NOT NULL,

                    stability_after   REAL    NOT NULL,
                    difficulty_after  REAL    NOT NULL,
                    scheduled_days    INTEGER NOT NULL,
                    -- Predicted probability of recall at review time. NULL on a first
                    -- review, where there was no memory state to predict from.
                    retrievability    REAL
                )
                """)
            try db.execute(sql: "CREATE INDEX idx_review_card ON review(card_id, reviewed_at)")
            try db.execute(sql: "CREATE INDEX idx_review_time ON review(reviewed_at DESC)")

            // Optimised FSRS parameters (`FR-SRS-08`) will live in `setting` under
            // `fsrs/parameters` when they exist — a settings row rather than a table,
            // because there is exactly one of them and a table with a permanent single row
            // invites a second.
            //
            // Deliberately **not** seeded here. A migration that writes a placeholder row
            // means "no optimised parameters yet" and "optimised parameters that happen to
            // be null" are the same state, and it puts a row in a table half the suite
            // reasonably expects to start empty — which is exactly what it did. Absent means
            // `FSRS.Parameters.default`.
        }
    }
}
