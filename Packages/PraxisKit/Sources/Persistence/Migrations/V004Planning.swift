import Foundation
import GRDB

/// Roadmaps, the day-by-day plan, and the diagnostic record.
/// `docs/04-data-model.md §4.3`.
///
/// Two deviations from the document, both deliberate:
///
/// 1. **`plan_item.session_id` is not here.** `docs/04 §4.3` gives it a foreign key to
///    `session`, which M4 creates. GRDB runs with `foreign_keys = ON`, so declaring a
///    reference to a table that does not exist yet fails at the first insert rather than at
///    creation — a trap that would look like a plan bug months from now. M4 adds the column
///    with `ALTER TABLE`, which is additive and forward-only like every other migration.
///
/// 2. **`diagnostic_run` and `diagnostic_response` are new.** `docs/16` lists only the four
///    planning tables for M3, and the diagnostic was presumably meant to ride on `session`
///    (`kind = 'diagnostic'`) with responses in `attempt` — both M4 tables. But `FR-DIA-04`
///    requires capturing correctness, latency, and confidence per probe *now*, and
///    invariant 3 in `CLAUDE.md` requires each of those durable before the UI advances. A
///    diagnostic probe is also not an `item`: it is asked once, never reviewed, and never
///    becomes a card. Keeping it in its own small pair of tables is what lets placement ship
///    before the session engine.
enum V004Planning {

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v004_planning") { db in

            // ── Planning ────────────────────────────────────────────────────────────────

            try db.execute(sql: """
                CREATE TABLE roadmap (
                    id             INTEGER PRIMARY KEY,
                    skill_id       INTEGER NOT NULL REFERENCES skill(id) ON DELETE CASCADE,
                    version        INTEGER NOT NULL DEFAULT 1,
                    horizon_days   INTEGER NOT NULL DEFAULT 30,
                    -- NULL means no model was involved: RoadmapBuilder produced this.
                    generated_by   TEXT,
                    prompt_version TEXT,
                    -- Why this order. Required whether a model wrote it or arithmetic did.
                    rationale_md   TEXT,
                    is_current     INTEGER NOT NULL DEFAULT 1,
                    created_at     INTEGER NOT NULL
                );
                """)
            // Regeneration keeps history rather than overwriting, so "which one is live"
            // needs to be answerable cheaply and unambiguously.
            try db.execute(sql: """
                CREATE INDEX idx_roadmap_current ON roadmap(skill_id, is_current, version DESC)
                """)

            try db.execute(sql: """
                CREATE TABLE roadmap_node (
                    id           INTEGER PRIMARY KEY,
                    roadmap_id   INTEGER NOT NULL REFERENCES roadmap(id) ON DELETE CASCADE,
                    concept_id   INTEGER REFERENCES concept(id) ON DELETE SET NULL,
                    title        TEXT    NOT NULL,
                    kind         TEXT    NOT NULL CHECK (kind IN
                                   ('learn','practice','project','assessment','review')),
                    sort_order   INTEGER NOT NULL,
                    est_minutes  INTEGER NOT NULL DEFAULT 30,
                    is_milestone INTEGER NOT NULL DEFAULT 0,
                    status       TEXT    NOT NULL DEFAULT 'pending'
                                   CHECK (status IN ('pending','in_progress','done','skipped')),
                    UNIQUE (roadmap_id, sort_order)
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_rnode_roadmap ON roadmap_node(roadmap_id, sort_order)")

            try db.execute(sql: """
                CREATE TABLE plan_day (
                    id              INTEGER PRIMARY KEY,
                    roadmap_id      INTEGER NOT NULL REFERENCES roadmap(id) ON DELETE CASCADE,
                    -- yyyymmdd in the user's local calendar, not UTC: "did I study today"
                    -- is a question about their day.
                    date_key        INTEGER NOT NULL,
                    planned_minutes INTEGER NOT NULL DEFAULT 0,
                    actual_minutes  INTEGER NOT NULL DEFAULT 0,
                    status          TEXT    NOT NULL DEFAULT 'planned'
                                      CHECK (status IN ('planned','partial','done','missed','rest')),
                    UNIQUE (roadmap_id, date_key)
                );
                """)

            try db.execute(sql: """
                CREATE TABLE plan_item (
                    id           INTEGER PRIMARY KEY,
                    plan_day_id  INTEGER NOT NULL REFERENCES plan_day(id) ON DELETE CASCADE,
                    node_id      INTEGER REFERENCES roadmap_node(id) ON DELETE SET NULL,
                    concept_id   INTEGER REFERENCES concept(id) ON DELETE SET NULL,
                    title        TEXT    NOT NULL DEFAULT '',
                    kind         TEXT    NOT NULL CHECK (kind IN
                                   ('learn','practice','review','quiz','project','interview')),
                    est_minutes  INTEGER NOT NULL DEFAULT 20,
                    sort_order   INTEGER NOT NULL DEFAULT 0,
                    status       TEXT    NOT NULL DEFAULT 'pending'
                                   CHECK (status IN ('pending','done','skipped','deferred'))
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_plan_item_day ON plan_item(plan_day_id, sort_order)")

            // ── Diagnostic ──────────────────────────────────────────────────────────────

            try db.execute(sql: """
                CREATE TABLE diagnostic_run (
                    id            INTEGER PRIMARY KEY,
                    uuid          TEXT    NOT NULL UNIQUE,
                    skill_id      INTEGER NOT NULL REFERENCES skill(id) ON DELETE CASCADE,
                    started_at    INTEGER NOT NULL,
                    ended_at      INTEGER,
                    theta         REAL    NOT NULL DEFAULT 1200,
                    -- Prior-inclusive Fisher information. theta_se derives from it, so the
                    -- estimate resumes exactly rather than approximately after a crash.
                    total_information REAL NOT NULL,
                    state         TEXT    NOT NULL DEFAULT 'active'
                                    CHECK (state IN ('active','completed','abandoned')),
                    termination   TEXT    CHECK (termination IN
                                    ('precision','probe_limit','time_limit','pool_exhausted')),
                    -- The probe pool, verbatim. Resuming has to offer the same questions in
                    -- the same order or the resumed run is a different measurement.
                    probe_pool_json TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(probe_pool_json)),
                    created_at    INTEGER NOT NULL
                );
                """)
            try db.execute(sql: """
                CREATE INDEX idx_diag_skill ON diagnostic_run(skill_id, started_at DESC)
                """)

            try db.execute(sql: """
                CREATE TABLE diagnostic_response (
                    id          INTEGER PRIMARY KEY,
                    run_id      INTEGER NOT NULL REFERENCES diagnostic_run(id) ON DELETE CASCADE,
                    probe_id    INTEGER NOT NULL,
                    concept_id  INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
                    difficulty  REAL    NOT NULL,
                    guessing    REAL    NOT NULL DEFAULT 0,
                    -- 'dont_know' is stored distinctly and permanently. Absent knowledge and
                    -- mistaken knowledge need opposite remedies, and only 'incorrect' ever
                    -- becomes a mistake row (UF-03).
                    outcome     TEXT    NOT NULL CHECK (outcome IN
                                  ('correct','incorrect','dont_know')),
                    latency_ms  INTEGER NOT NULL DEFAULT 0,
                    -- NULL when skipped, which is explicitly allowed. Never store a 0 here:
                    -- it would read as "least confident" and quietly poison the calibration
                    -- analysis this column exists for.
                    confidence  INTEGER CHECK (confidence BETWEEN 1 AND 5),
                    answered_at INTEGER NOT NULL,
                    sort_order  INTEGER NOT NULL DEFAULT 0,
                    UNIQUE (run_id, probe_id)
                );
                """)
            try db.execute(sql: """
                CREATE INDEX idx_diag_response_run ON diagnostic_response(run_id, sort_order)
                """)
        }
    }
}
