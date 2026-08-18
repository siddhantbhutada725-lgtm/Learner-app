import Foundation
import GRDB

/// Mistakes, the patterns they form, and what the app believes about the learner.
/// `docs/04-data-model.md §4.7–4.8`.
///
/// **`mistake` hangs off `attempt` and cascades with it.** A mistake is an interpretation of
/// an attempt, never a record in its own right — if the attempt goes, the interpretation of
/// it is meaningless. `concept_id` and `skill_id` are `SET NULL` instead, because a mistake
/// outlives the concept it was filed under: deleting a concept should not quietly delete the
/// evidence that it was being got wrong.
///
/// **`user_override` is sticky (`FR-MIS-08`).** Once the learner recategorises a mistake, no
/// later classification may overwrite it. The column is the flag a re-classification pass
/// has to check, and `MistakeRepository.reclassify` is where that is enforced.
///
/// **The two vector columns are deliberately nullable and deliberately unused.**
/// `embedding_id` and `centroid_id` point into a vector store that does not exist yet. They
/// are here rather than in a later migration because migrations are forward-only and
/// additive, and a column that is NULL for a while costs nothing — whereas a `v008` whose
/// entire content is two integer columns is a migration written to correct an omission.
enum V007Mistakes {

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v007_mistakes") { db in

            // ── Patterns first: `mistake.pattern_id` references it ──────────────────────
            try db.execute(sql: """
                CREATE TABLE mistake_pattern (
                    id             INTEGER PRIMARY KEY,
                    uuid           TEXT    NOT NULL UNIQUE,
                    skill_id       INTEGER REFERENCES skill(id) ON DELETE CASCADE,
                    label          TEXT    NOT NULL,
                    description_md TEXT,
                    category       TEXT    NOT NULL CHECK (category IN
                                     ('conceptual','procedural','careless','recall',
                                      'time_management','misread','overconfidence')),
                    occurrences    INTEGER NOT NULL DEFAULT 0,
                    first_seen_at  INTEGER NOT NULL,
                    last_seen_at   INTEGER NOT NULL,
                    -- `unknown` is the honest default and the common state. `FR-MIS-06`
                    -- forbids calling a direction before there is enough of a sample, and
                    -- `trend_n` is what the guard reads — a trend without its sample size
                    -- is a claim with no way to check it.
                    trend          TEXT    NOT NULL DEFAULT 'unknown'
                                     CHECK (trend IN ('unknown','improving','flat','worsening')),
                    trend_n        INTEGER NOT NULL DEFAULT 0,
                    centroid_id    INTEGER,
                    resolved_at    INTEGER,
                    created_at     INTEGER NOT NULL,
                    updated_at     INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_pattern_skill ON mistake_pattern(skill_id, last_seen_at DESC)
                 WHERE resolved_at IS NULL
                """)

            try db.execute(sql: """
                CREATE TABLE mistake (
                    id            INTEGER PRIMARY KEY,
                    uuid          TEXT    NOT NULL UNIQUE,
                    attempt_id    INTEGER NOT NULL REFERENCES attempt(id) ON DELETE CASCADE,
                    concept_id    INTEGER REFERENCES concept(id) ON DELETE SET NULL,
                    skill_id      INTEGER REFERENCES skill(id)   ON DELETE SET NULL,
                    category      TEXT    NOT NULL CHECK (category IN
                                    ('conceptual','procedural','careless','recall',
                                     'time_management','misread','overconfidence')),
                    subtype       TEXT,
                    summary       TEXT    NOT NULL,
                    why_md        TEXT,
                    fix_md        TEXT,
                    severity      INTEGER NOT NULL DEFAULT 2 CHECK (severity BETWEEN 1 AND 3),
                    classified_by TEXT,
                    user_override INTEGER NOT NULL DEFAULT 0,
                    pattern_id    INTEGER REFERENCES mistake_pattern(id) ON DELETE SET NULL,
                    embedding_id  INTEGER,
                    dismissed_at  INTEGER,
                    created_at    INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_mistake_concept ON mistake(concept_id, created_at DESC)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_mistake_pattern ON mistake(pattern_id, created_at DESC)
                """)
            try db.execute(sql: """
                CREATE INDEX idx_mistake_cat ON mistake(category, created_at DESC)
                """)
            // One mistake per attempt. Classification is idempotent — a retried or re-run
            // job must update the interpretation, not file a second one, or a single wrong
            // answer becomes a pattern by itself.
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_mistake_attempt ON mistake(attempt_id)
                """)

            // ── The learner model ───────────────────────────────────────────────────────
            try db.execute(sql: """
                CREATE TABLE learner_trait (
                    id            INTEGER PRIMARY KEY,
                    key           TEXT    NOT NULL,
                    scope         TEXT    NOT NULL DEFAULT 'global',
                    value_json    TEXT    NOT NULL CHECK (json_valid(value_json)),
                    confidence    REAL    NOT NULL DEFAULT 0.3
                                    CHECK (confidence BETWEEN 0 AND 1),
                    evidence_n    INTEGER NOT NULL DEFAULT 0,
                    source        TEXT    NOT NULL CHECK (source IN
                                    ('observed','inferred','user_stated','user_edited')),
                    -- A pinned trait never decays: the learner said it, and time passing is
                    -- not evidence against something you were told.
                    pinned        INTEGER NOT NULL DEFAULT 0,
                    first_seen_at INTEGER NOT NULL,
                    updated_at    INTEGER NOT NULL,
                    deleted_at    INTEGER,
                    UNIQUE (key, scope)
                )
                """)

            try db.execute(sql: """
                CREATE TABLE trait_evidence (
                    id         INTEGER PRIMARY KEY,
                    trait_id   INTEGER NOT NULL REFERENCES learner_trait(id) ON DELETE CASCADE,
                    event_id   INTEGER REFERENCES event(id) ON DELETE SET NULL,
                    note       TEXT NOT NULL,
                    delta      REAL NOT NULL,
                    at         INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                CREATE INDEX idx_evidence_trait ON trait_evidence(trait_id, at DESC)
                """)

            // `FR-LMD-02` — no unsourced beliefs — is **not** enforced by a trigger, and
            // `docs/04 §4.8` saying it is does not survive contact with SQLite.
            //
            // The rule is "a trait has at least one evidence row by the end of the
            // transaction". SQLite has no deferred triggers and no deferrable CHECK: an
            // `AFTER INSERT` trigger on `learner_trait` runs before any evidence row can
            // exist, since evidence references the trait's own id, so the only trigger that
            // could be written here would reject every insert including the correct ones.
            //
            // It is enforced in `MistakeRepository` instead, by not offering a way to break
            // it: traits are written by `upsertTrait(_:evidence:)`, which takes the evidence
            // as a non-optional argument and writes both in one transaction. There is no
            // trait-only insert to call. A test asserts the invariant over the table rather
            // than over the API, so a future second writer is caught too.
        }
    }
}
