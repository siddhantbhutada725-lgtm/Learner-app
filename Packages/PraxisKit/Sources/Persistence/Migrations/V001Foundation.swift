import Foundation
import GRDB

/// The foundation schema: identity, settings, the event journal, the undo journal, and the
/// backup ledger. Everything M0 needs to guarantee that nothing is ever lost.
///
/// Conventions (`docs/04-data-model.md §2`): epoch-millisecond integers for time, `TEXT`
/// enums with `CHECK` constraints so the schema reads clearly in `sqlite3`, `deleted_at` for
/// soft deletion, partial indexes that encode the soft-delete rule physically.
enum V001Foundation {

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v001_foundation") { db in

            // MARK: Identity

            try db.execute(sql: """
                CREATE TABLE profile (
                    id           INTEGER PRIMARY KEY CHECK (id = 1),
                    display_name TEXT    NOT NULL DEFAULT 'Me',
                    timezone     TEXT    NOT NULL DEFAULT 'UTC',
                    created_at   INTEGER NOT NULL,
                    updated_at   INTEGER NOT NULL
                );
                """)

            try db.execute(sql: """
                CREATE TABLE setting (
                    key        TEXT PRIMARY KEY,
                    value_json TEXT    NOT NULL CHECK (json_valid(value_json)),
                    updated_at INTEGER NOT NULL
                );
                """)

            // MARK: Event journal
            //
            // Append-only, and deliberately without foreign keys: the journal must outlive
            // the rows it describes, which is the entire point of keeping history. IDs are
            // soft references. STRICT because this table will be read by tooling for years
            // and loose typing is how a journal rots (ADR-009).

            try db.execute(sql: """
                CREATE TABLE event (
                    id             INTEGER PRIMARY KEY,
                    at             INTEGER NOT NULL,
                    kind           TEXT    NOT NULL,
                    skill_id       INTEGER,
                    concept_id     INTEGER,
                    session_id     INTEGER,
                    item_id        INTEGER,
                    card_id        INTEGER,
                    payload_json   TEXT    NOT NULL DEFAULT '{}',
                    schema_version INTEGER NOT NULL DEFAULT 1
                ) STRICT;
                """)

            try db.execute(sql: "CREATE INDEX idx_event_at    ON event(at DESC)")
            try db.execute(sql: "CREATE INDEX idx_event_kind  ON event(kind, at DESC)")
            try db.execute(sql: "CREATE INDEX idx_event_skill ON event(skill_id, at DESC)")

            // MARK: Undo journal
            //
            // One user action = one group_uuid. Undo replays the group's inverse operations
            // in reverse order inside a single transaction. Survives relaunch, which is
            // exactly what UndoManager alone cannot do (ADR-010).

            try db.execute(sql: """
                CREATE TABLE change_log (
                    id          INTEGER PRIMARY KEY,
                    group_uuid  TEXT    NOT NULL,
                    label       TEXT    NOT NULL,
                    table_name  TEXT    NOT NULL,
                    row_id      INTEGER NOT NULL,
                    operation   TEXT    NOT NULL
                                  CHECK (operation IN ('insert','update','delete')),
                    before_json TEXT CHECK (before_json IS NULL OR json_valid(before_json)),
                    after_json  TEXT CHECK (after_json  IS NULL OR json_valid(after_json)),
                    at          INTEGER NOT NULL,
                    undone_at   INTEGER
                );
                """)

            try db.execute(sql: "CREATE INDEX idx_change_group ON change_log(group_uuid, id)")
            try db.execute(sql: "CREATE INDEX idx_change_time  ON change_log(at DESC)")

            // MARK: Backups

            try db.execute(sql: """
                CREATE TABLE backup_record (
                    id             INTEGER PRIMARY KEY,
                    path           TEXT    NOT NULL,
                    kind           TEXT    NOT NULL CHECK (kind IN
                                     ('hourly','daily','weekly','manual','pre_migration')),
                    byte_size      INTEGER NOT NULL,
                    sha256         TEXT    NOT NULL,
                    schema_version INTEGER NOT NULL,
                    verified       INTEGER NOT NULL DEFAULT 0,
                    created_at     INTEGER NOT NULL
                );
                """)

            try db.execute(sql: "CREATE INDEX idx_backup_created ON backup_record(created_at DESC)")

            // MARK: Seed

            let now = Int64(Date().timeIntervalSince1970 * 1000)
            try db.execute(
                sql: """
                    INSERT INTO profile (id, display_name, timezone, created_at, updated_at)
                    VALUES (1, 'Me', ?, ?, ?)
                    """,
                arguments: [TimeZone.current.identifier, now, now]
            )
        }
    }
}
