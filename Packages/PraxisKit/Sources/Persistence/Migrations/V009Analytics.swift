import Foundation
import GRDB

enum V009Analytics {
    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v009_analytics") { db in
            try db.execute(sql: """
                CREATE TABLE daily_rollup (
                    date_key INTEGER NOT NULL,
                    skill_id INTEGER NOT NULL DEFAULT 0,
                    sessions INTEGER NOT NULL DEFAULT 0,
                    study_seconds INTEGER NOT NULL DEFAULT 0,
                    focus_seconds INTEGER NOT NULL DEFAULT 0,
                    items_attempted INTEGER NOT NULL DEFAULT 0,
                    items_correct INTEGER NOT NULL DEFAULT 0,
                    reviews_done INTEGER NOT NULL DEFAULT 0,
                    reviews_correct INTEGER NOT NULL DEFAULT 0,
                    cards_created INTEGER NOT NULL DEFAULT 0,
                    mistakes INTEGER NOT NULL DEFAULT 0,
                    concepts_touched INTEGER NOT NULL DEFAULT 0,
                    cost_usd REAL NOT NULL DEFAULT 0,
                    computed_at INTEGER NOT NULL,
                    PRIMARY KEY (date_key, skill_id)
                )
                """)
            try db.execute(sql: """
                CREATE TABLE streak (
                    id INTEGER PRIMARY KEY CHECK (id = 1),
                    current_days INTEGER NOT NULL DEFAULT 0,
                    longest_days INTEGER NOT NULL DEFAULT 0,
                    last_active_key INTEGER,
                    freezes_left INTEGER NOT NULL DEFAULT 2
                )
                """)
            try db.execute(sql:
                "INSERT INTO streak(id) VALUES (1)")
        }
    }
}
