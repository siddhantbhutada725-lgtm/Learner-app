import Foundation
import GRDB

/// Sessions, items, and attempts. `docs/04-data-model.md §4.4–4.5`.
///
/// This is the milestone that makes `plan_item.session_id` possible: `docs/04 §4.3` always
/// specified that column, and `v004` deliberately left it out rather than declare a foreign
/// key to a table that did not exist yet ([ADR-022](docs/19-decision-log.md)). It is added
/// here by `ALTER TABLE`, which is additive and forward-only like every other migration.
enum V005Session {

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v005_session") { db in

            // ── Items ───────────────────────────────────────────────────────────────────
            // Created before `session` because `session_checkpoint` references `item`.

            try db.execute(sql: """
                CREATE TABLE item (
                    id              INTEGER PRIMARY KEY,
                    uuid            TEXT    NOT NULL UNIQUE,
                    skill_id        INTEGER REFERENCES skill(id) ON DELETE CASCADE,
                    kind            TEXT    NOT NULL CHECK (kind IN
                                      ('mcq','multi_select','short_answer','long_answer','coding',
                                       'debugging','system_design','practical_task','interview')),
                    difficulty_band TEXT    NOT NULL CHECK (difficulty_band IN
                                      ('easy','medium','hard','expert')),
                    -- The band is the guess; this is the measurement. Seeded from the band
                    -- and corrected by every attempt.
                    elo_rating      REAL    NOT NULL DEFAULT 1200,
                    elo_n           INTEGER NOT NULL DEFAULT 0,
                    prompt_md       TEXT    NOT NULL,
                    answer_md       TEXT,
                    explanation_md  TEXT,
                    rubric_json     TEXT CHECK (rubric_json IS NULL OR json_valid(rubric_json)),
                    language        TEXT,
                    starter_code    TEXT,
                    time_limit_sec  INTEGER,

                    origin          TEXT    NOT NULL CHECK (origin IN ('ai','user','import')),
                    model_id        TEXT,
                    prompt_version  TEXT,
                    -- Idempotency for generation (FR-ITM-10): a retry with the same seed
                    -- must not produce a second copy.
                    gen_seed        TEXT,
                    source_name     TEXT,
                    source_url      TEXT,
                    source_license  TEXT,

                    -- FR-ITM-04. Only 'cross_model' and above may move mastery (FR-ITM-05);
                    -- that rule lives in VerificationStatus, not in a CHECK, because it is a
                    -- comparison rather than a set membership.
                    verification    TEXT    NOT NULL DEFAULT 'unverified' CHECK (verification IN
                                      ('unverified','self_consistent','cross_model','executed',
                                       'user_confirmed','rejected')),
                    verified_at     INTEGER,
                    verify_notes    TEXT,

                    times_shown     INTEGER NOT NULL DEFAULT 0,
                    last_shown_at   INTEGER,
                    -- Dedup across generations, independent of the seed: two runs that
                    -- happen to produce identical text are the same item however they were
                    -- asked for.
                    content_hash    TEXT    NOT NULL,
                    created_at      INTEGER NOT NULL,
                    updated_at      INTEGER NOT NULL,
                    deleted_at      INTEGER
                );
                """)
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_item_hash ON item(content_hash) WHERE deleted_at IS NULL
                """)
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_item_seed ON item(gen_seed) WHERE gen_seed IS NOT NULL
                """)
            // The pool query: give me a verified item for this skill at this band that the
            // learner hasn't seen recently.
            try db.execute(sql: """
                CREATE INDEX idx_item_pool
                    ON item(skill_id, verification, difficulty_band, last_shown_at)
                    WHERE deleted_at IS NULL
                """)

            try db.execute(sql: """
                CREATE TABLE item_option (
                    id         INTEGER PRIMARY KEY,
                    item_id    INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                    sort_order INTEGER NOT NULL,
                    body_md    TEXT    NOT NULL,
                    is_correct INTEGER NOT NULL DEFAULT 0,
                    -- Why this distractor is tempting. A wrong option is only instructive if
                    -- the learner finds out what it was testing.
                    rationale  TEXT
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_option_item ON item_option(item_id, sort_order)")

            try db.execute(sql: """
                CREATE TABLE item_concept (
                    item_id    INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                    concept_id INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
                    weight     REAL    NOT NULL DEFAULT 1.0,
                    PRIMARY KEY (item_id, concept_id)
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_ic_concept ON item_concept(concept_id)")

            // FR-ITM-06. Hidden tests run but are not shown before submission, so a solution
            // cannot be written to the visible cases alone.
            try db.execute(sql: """
                CREATE TABLE item_test (
                    id         INTEGER PRIMARY KEY,
                    item_id    INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                    sort_order INTEGER NOT NULL,
                    input      TEXT NOT NULL,
                    expected   TEXT NOT NULL,
                    is_hidden  INTEGER NOT NULL DEFAULT 0,
                    timeout_ms INTEGER NOT NULL DEFAULT 2000
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_test_item ON item_test(item_id, sort_order)")

            // ── Sessions ────────────────────────────────────────────────────────────────

            try db.execute(sql: """
                CREATE TABLE session (
                    id             INTEGER PRIMARY KEY,
                    uuid           TEXT    NOT NULL UNIQUE,
                    skill_id       INTEGER REFERENCES skill(id) ON DELETE SET NULL,
                    kind           TEXT    NOT NULL CHECK (kind IN
                                     ('study','review','drill','interview','diagnostic','freeform')),
                    started_at     INTEGER NOT NULL,
                    ended_at       INTEGER,
                    planned_minutes  INTEGER NOT NULL DEFAULT 25,
                    elapsed_seconds  INTEGER NOT NULL DEFAULT 0,
                    -- Key-window time only. Tracked apart from elapsed because a session
                    -- left open in a background window is not study (FR-SES-05).
                    focus_seconds    INTEGER NOT NULL DEFAULT 0,
                    state          TEXT    NOT NULL DEFAULT 'active'
                                     CHECK (state IN ('active','paused','completed','abandoned','expired')),
                    items_attempted  INTEGER NOT NULL DEFAULT 0,
                    items_correct    INTEGER NOT NULL DEFAULT 0,
                    mood_before      INTEGER CHECK (mood_before BETWEEN 1 AND 5),
                    mood_after       INTEGER CHECK (mood_after BETWEEN 1 AND 5),
                    recap_md         TEXT,
                    -- When it was paused, so expiry is computable without scanning events.
                    paused_at        INTEGER,
                    created_at     INTEGER NOT NULL,
                    updated_at     INTEGER NOT NULL
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_session_started ON session(started_at DESC)")
            try db.execute(sql: """
                CREATE INDEX idx_session_skill ON session(skill_id, started_at DESC)
                """)
            // Partial index: "is there something to resume" is asked on every launch and
            // must not scan the whole history to answer.
            try db.execute(sql: """
                CREATE INDEX idx_session_active ON session(state)
                    WHERE state IN ('active','paused')
                """)

            try db.execute(sql: """
                CREATE TABLE session_segment (
                    id            INTEGER PRIMARY KEY,
                    session_id    INTEGER NOT NULL REFERENCES session(id) ON DELETE CASCADE,
                    kind          TEXT    NOT NULL CHECK (kind IN
                                    ('learn','example','practice','quiz','code','flashcard','recap')),
                    sort_order    INTEGER NOT NULL,
                    concept_id    INTEGER REFERENCES concept(id) ON DELETE SET NULL,
                    started_at    INTEGER,
                    ended_at      INTEGER,
                    content_md    TEXT,
                    state         TEXT NOT NULL DEFAULT 'pending'
                                    CHECK (state IN ('pending','active','done','skipped')),
                    UNIQUE (session_id, sort_order)
                );
                """)
            try db.execute(sql: """
                CREATE INDEX idx_segment_session ON session_segment(session_id, sort_order)
                """)

            // One row per session, overwritten in place: cheap, bounded, and the thing that
            // makes FR-SES-04 achievable. Everything needed to land within one user action
            // of where they were, including what they had typed.
            try db.execute(sql: """
                CREATE TABLE session_checkpoint (
                    session_id      INTEGER PRIMARY KEY REFERENCES session(id) ON DELETE CASCADE,
                    at              INTEGER NOT NULL,
                    segment_index   INTEGER NOT NULL DEFAULT 0,
                    item_id         INTEGER REFERENCES item(id) ON DELETE SET NULL,
                    draft_answer    TEXT,
                    elapsed_seconds INTEGER NOT NULL DEFAULT 0,
                    focus_seconds   INTEGER NOT NULL DEFAULT 0,
                    ui_state_json   TEXT NOT NULL DEFAULT '{}' CHECK (json_valid(ui_state_json))
                );
                """)

            try db.execute(sql: """
                CREATE TABLE attempt (
                    id              INTEGER PRIMARY KEY,
                    uuid            TEXT    NOT NULL UNIQUE,
                    item_id         INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
                    session_id      INTEGER REFERENCES session(id) ON DELETE SET NULL,
                    started_at      INTEGER NOT NULL,
                    submitted_at    INTEGER NOT NULL,
                    latency_ms      INTEGER NOT NULL,
                    response_text   TEXT,
                    response_json   TEXT CHECK (response_json IS NULL OR json_valid(response_json)),
                    -- NULL until graded. Free-text answers advance the UI optimistically and
                    -- are scored afterwards, so "not yet graded" and "wrong" must stay
                    -- distinguishable — collapsing them would dent mastery before a model
                    -- had looked at the answer.
                    is_correct      INTEGER,
                    score           REAL CHECK (score IS NULL OR (score >= 0 AND score <= 1)),
                    grading_method  TEXT CHECK (grading_method IN
                                      ('exact','test_run','rubric_ai','self')),
                    grader_model    TEXT,
                    feedback_md     TEXT,
                    confidence_pre  INTEGER CHECK (confidence_pre  BETWEEN 1 AND 5),
                    confidence_post INTEGER CHECK (confidence_post BETWEEN 1 AND 5),
                    hints_used      INTEGER NOT NULL DEFAULT 0,
                    was_disputed    INTEGER NOT NULL DEFAULT 0,
                    -- Snapshots, so the ability trace is reconstructable without replaying
                    -- every attempt in order.
                    theta_before    REAL,
                    theta_after     REAL,
                    created_at      INTEGER NOT NULL
                );
                """)
            try db.execute(sql: """
                CREATE INDEX idx_attempt_item ON attempt(item_id, submitted_at DESC)
                """)
            try db.execute(sql: "CREATE INDEX idx_attempt_session ON attempt(session_id)")
            try db.execute(sql: "CREATE INDEX idx_attempt_time ON attempt(submitted_at DESC)")

            // ── The column v004 deferred (ADR-022) ──────────────────────────────────────
            // Additive, and now legal: `session` exists.
            try db.execute(sql: """
                ALTER TABLE plan_item ADD COLUMN session_id INTEGER
                    REFERENCES session(id) ON DELETE SET NULL
                """)
        }
    }
}
