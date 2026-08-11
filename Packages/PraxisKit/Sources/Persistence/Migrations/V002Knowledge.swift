import Foundation
import GRDB

/// The knowledge structure: domains, skills, concepts, the prerequisite DAG, and the mastery
/// projection. `docs/04-data-model.md §4.2`.
enum V002Knowledge {

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v002_knowledge") { db in

            try db.execute(sql: """
                CREATE TABLE domain (
                    id          INTEGER PRIMARY KEY,
                    uuid        TEXT    NOT NULL UNIQUE,
                    name        TEXT    NOT NULL,
                    icon        TEXT,
                    color_hex   TEXT,
                    sort_order  INTEGER NOT NULL DEFAULT 0,
                    is_builtin  INTEGER NOT NULL DEFAULT 0,
                    created_at  INTEGER NOT NULL,
                    updated_at  INTEGER NOT NULL,
                    deleted_at  INTEGER
                );
                """)

            try db.execute(sql: """
                CREATE TABLE skill (
                    id                    INTEGER PRIMARY KEY,
                    uuid                  TEXT    NOT NULL UNIQUE,
                    domain_id             INTEGER NOT NULL REFERENCES domain(id) ON DELETE RESTRICT,
                    name                  TEXT    NOT NULL,
                    summary               TEXT,
                    goal                  TEXT,
                    target_date           INTEGER,
                    status                TEXT    NOT NULL DEFAULT 'active'
                                            CHECK (status IN ('active','paused','completed','archived')),
                    weekly_minutes_target INTEGER NOT NULL DEFAULT 300,
                    diagnostic_done_at    INTEGER,
                    last_studied_at       INTEGER,
                    created_at            INTEGER NOT NULL,
                    updated_at            INTEGER NOT NULL,
                    deleted_at            INTEGER
                );
                """)
            try db.execute(sql: """
                CREATE INDEX idx_skill_domain ON skill(domain_id) WHERE deleted_at IS NULL
                """)

            try db.execute(sql: """
                CREATE TABLE concept (
                    id               INTEGER PRIMARY KEY,
                    uuid             TEXT    NOT NULL UNIQUE,
                    skill_id         INTEGER NOT NULL REFERENCES skill(id) ON DELETE CASCADE,
                    name             TEXT    NOT NULL,
                    summary          TEXT,
                    body_md          TEXT,
                    difficulty_band  TEXT    NOT NULL DEFAULT 'medium'
                                       CHECK (difficulty_band IN ('easy','medium','hard','expert')),
                    est_minutes      INTEGER NOT NULL DEFAULT 30,
                    depth            INTEGER NOT NULL DEFAULT 0,
                    origin           TEXT    NOT NULL DEFAULT 'ai'
                                       CHECK (origin IN ('ai','user','import')),
                    user_state       TEXT    NOT NULL DEFAULT 'normal'
                                       CHECK (user_state IN ('normal','known','not_relevant','focus')),
                    created_at       INTEGER NOT NULL,
                    updated_at       INTEGER NOT NULL,
                    deleted_at       INTEGER
                );
                """)
            // Names are unique per skill, but only among the living — otherwise deleting a
            // concept would permanently reserve its name.
            try db.execute(sql: """
                CREATE UNIQUE INDEX idx_concept_name ON concept(skill_id, name)
                WHERE deleted_at IS NULL
                """)
            try db.execute(sql: """
                CREATE INDEX idx_concept_skill ON concept(skill_id, depth) WHERE deleted_at IS NULL
                """)

            try db.execute(sql: """
                CREATE TABLE concept_edge (
                    id         INTEGER PRIMARY KEY,
                    from_id    INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
                    to_id      INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
                    kind       TEXT    NOT NULL DEFAULT 'prerequisite'
                                 CHECK (kind IN ('prerequisite','related','refines')),
                    weight     REAL    NOT NULL DEFAULT 1.0,
                    origin     TEXT    NOT NULL DEFAULT 'ai'
                                 CHECK (origin IN ('ai','user','import')),
                    created_at INTEGER NOT NULL,
                    UNIQUE (from_id, to_id, kind),
                    CHECK (from_id <> to_id)
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_edge_to ON concept_edge(to_id, kind)")

            // A projection, rebuildable from attempts and reviews. Never authoritative.
            try db.execute(sql: """
                CREATE TABLE concept_mastery (
                    concept_id        INTEGER PRIMARY KEY REFERENCES concept(id) ON DELETE CASCADE,
                    theta             REAL    NOT NULL DEFAULT 1200,
                    theta_se          REAL    NOT NULL DEFAULT 400,
                    evidence_n        INTEGER NOT NULL DEFAULT 0,
                    retention_est     REAL,
                    coverage          REAL    NOT NULL DEFAULT 0,
                    subtopics_probed  INTEGER NOT NULL DEFAULT 0,
                    subtopics_total   INTEGER NOT NULL DEFAULT 0,
                    card_count        INTEGER NOT NULL DEFAULT 0,
                    last_practised_at INTEGER,
                    mastery_score     REAL    NOT NULL DEFAULT 0,
                    is_propagated     INTEGER NOT NULL DEFAULT 0,
                    computed_at       INTEGER NOT NULL
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_mastery_score ON concept_mastery(mastery_score)")

            try seedDomains(db)
        }
    }

    /// The twelve built-in domains (`FR-KNW-02`).
    ///
    /// Seeded in the migration rather than on first launch so that every database at v002
    /// has identical ids — which makes fixtures, backups, and any future sync comparable.
    /// They are ordinary rows: renameable, archivable, and not privileged over anything the
    /// user creates.
    private static func seedDomains(_ db: GRDB.Database) throws {
        let now = Int64(Date().timeIntervalSince1970 * 1000)

        let domains: [(name: String, icon: String, color: String)] = [
            ("Data Structures & Algorithms", "chart.bar.doc.horizontal", "#4C6EF5"),
            ("Programming",                  "chevron.left.forwardslash.chevron.right", "#7048E8"),
            ("AI & Machine Learning",        "brain",                    "#AE3EC9"),
            ("Web Development",              "globe",                    "#1098AD"),
            ("DevOps & Infrastructure",      "server.rack",              "#0CA678"),
            ("System Design",                "square.grid.3x3",          "#37B24D"),
            ("Mathematics",                  "function",                 "#F59F00"),
            ("Electronics",                  "cpu",                      "#F76707"),
            ("Languages",                    "character.bubble",         "#E8590C"),
            ("Interview Preparation",        "person.2",                 "#F03E3E"),
            ("Certifications",               "checkmark.seal",           "#C2255C"),
            ("Other",                        "square.dashed",            "#868E96"),
        ]

        for (index, domain) in domains.enumerated() {
            try db.execute(
                sql: """
                    INSERT INTO domain
                        (uuid, name, icon, color_hex, sort_order, is_builtin, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, 1, ?, ?)
                    """,
                arguments: [UUID().uuidString, domain.name, domain.icon,
                            domain.color, index, now, now]
            )
        }
    }
}
