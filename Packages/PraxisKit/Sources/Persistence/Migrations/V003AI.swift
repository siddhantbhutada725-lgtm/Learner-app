import Foundation
import GRDB

/// Provider configuration, the durable job outbox, the call log, quota windows, and the
/// response cache. `docs/04-data-model.md §4.10`.
///
/// Note what is *not* here: no API keys. Providers store a `keychain_ref` — an account name
/// — and nothing else (`NFR-SEC-01`).
enum V003AI {

    static func register(in migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v003_ai") { db in

            try db.execute(sql: """
                CREATE TABLE provider (
                    id            INTEGER PRIMARY KEY,
                    uuid          TEXT    NOT NULL UNIQUE,
                    kind          TEXT    NOT NULL CHECK (kind IN
                                    ('ollama','lmstudio','gemini','openai_compatible',
                                     'anthropic','coreml')),
                    display_name  TEXT    NOT NULL,
                    base_url      TEXT,
                    keychain_ref  TEXT,
                    enabled       INTEGER NOT NULL DEFAULT 1,
                    priority      INTEGER NOT NULL DEFAULT 100,
                    is_local      INTEGER NOT NULL DEFAULT 0,
                    -- The real price of a free tier. Surfaced in Settings and on every row
                    -- of the egress log (ADR-021).
                    trains_on_data INTEGER NOT NULL DEFAULT 0,
                    terms_checked_at INTEGER,
                    config_json   TEXT    NOT NULL DEFAULT '{}' CHECK (json_valid(config_json)),
                    created_at    INTEGER NOT NULL,
                    updated_at    INTEGER NOT NULL,
                    deleted_at    INTEGER
                );
                """)

            try db.execute(sql: """
                CREATE TABLE model (
                    id                   INTEGER PRIMARY KEY,
                    provider_id          INTEGER NOT NULL REFERENCES provider(id) ON DELETE CASCADE,
                    model_id             TEXT    NOT NULL,
                    tier                 INTEGER NOT NULL CHECK (tier BETWEEN 0 AND 3),
                    context_tokens       INTEGER NOT NULL DEFAULT 8192,
                    max_output_tokens    INTEGER NOT NULL DEFAULT 4096,
                    -- Non-zero cost makes a model unreachable under ADR-021. Kept as real
                    -- columns rather than a flag so raising the ceiling above $0.00 later
                    -- is one setting, not a migration.
                    input_cost_per_mtok  REAL    NOT NULL DEFAULT 0,
                    output_cost_per_mtok REAL    NOT NULL DEFAULT 0,
                    supports_json_schema INTEGER NOT NULL DEFAULT 0,
                    supports_streaming   INTEGER NOT NULL DEFAULT 1,
                    is_local             INTEGER NOT NULL DEFAULT 0,
                    enabled              INTEGER NOT NULL DEFAULT 1,
                    -- Free-tier allowances. NULL means unlimited (T0/T1).
                    requests_per_minute  INTEGER,
                    requests_per_day     INTEGER,
                    tokens_per_day       INTEGER,
                    created_at           INTEGER NOT NULL,
                    UNIQUE (provider_id, model_id)
                );
                """)

            // Sliding quota windows, persisted so a relaunch doesn't reset what a provider
            // has already counted against us.
            try db.execute(sql: """
                CREATE TABLE quota_usage (
                    id          INTEGER PRIMARY KEY,
                    model_id    INTEGER NOT NULL REFERENCES model(id) ON DELETE CASCADE,
                    at          INTEGER NOT NULL,
                    tokens      INTEGER NOT NULL DEFAULT 0,
                    -- Set when the provider itself said no. Until this passes, the window is
                    -- treated as spent regardless of our own count (10 § 5).
                    blocked_until INTEGER
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_quota_model ON quota_usage(model_id, at DESC)")

            // The durable outbox. Survives quit, crash, and offline (FR-AIO-05).
            try db.execute(sql: """
                CREATE TABLE ai_job (
                    id               INTEGER PRIMARY KEY,
                    uuid             TEXT    NOT NULL UNIQUE,
                    capability       TEXT    NOT NULL,
                    payload_json     TEXT    NOT NULL CHECK (json_valid(payload_json)),
                    priority         INTEGER NOT NULL DEFAULT 50,
                    state            TEXT    NOT NULL DEFAULT 'queued' CHECK (state IN
                                       ('queued','running','succeeded','failed',
                                        'deferred','cancelled','dead')),
                    attempts         INTEGER NOT NULL DEFAULT 0,
                    max_attempts     INTEGER NOT NULL DEFAULT 4,
                    next_attempt_at  INTEGER,
                    idempotency_key  TEXT UNIQUE,
                    requires_network INTEGER NOT NULL DEFAULT 1,
                    result_json      TEXT CHECK (result_json IS NULL OR json_valid(result_json)),
                    error_message    TEXT,
                    created_at       INTEGER NOT NULL,
                    updated_at       INTEGER NOT NULL
                );
                """)
            try db.execute(sql: """
                CREATE INDEX idx_job_ready ON ai_job(state, priority, next_attempt_at)
                """)

            // Every model invocation. Cost, latency, reproducibility, and what data classes
            // left the machine (FR-AIO-07, NFR-SEC-05).
            try db.execute(sql: """
                CREATE TABLE ai_call (
                    id             INTEGER PRIMARY KEY,
                    job_id         INTEGER REFERENCES ai_job(id) ON DELETE SET NULL,
                    capability     TEXT    NOT NULL,
                    provider_kind  TEXT    NOT NULL,
                    model_id       TEXT    NOT NULL,
                    tier           INTEGER NOT NULL,
                    prompt_version TEXT    NOT NULL DEFAULT '',
                    prompt_hash    TEXT    NOT NULL DEFAULT '',
                    tokens_in      INTEGER NOT NULL DEFAULT 0,
                    tokens_out     INTEGER NOT NULL DEFAULT 0,
                    cached_tokens  INTEGER NOT NULL DEFAULT 0,
                    cost_usd       REAL    NOT NULL DEFAULT 0,
                    latency_ms     INTEGER NOT NULL DEFAULT 0,
                    ttft_ms        INTEGER,
                    outcome        TEXT    NOT NULL CHECK (outcome IN
                                     ('ok','schema_error','repaired','timeout','rate_limited',
                                      'provider_error','cancelled','budget_blocked')),
                    egress_classes TEXT    NOT NULL DEFAULT '[]' CHECK (json_valid(egress_classes)),
                    trains_on_data INTEGER NOT NULL DEFAULT 0,
                    at             INTEGER NOT NULL
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_call_time ON ai_call(at DESC)")
            try db.execute(sql: "CREATE INDEX idx_call_capability ON ai_call(capability, at DESC)")

            try db.execute(sql: """
                CREATE TABLE response_cache (
                    prompt_hash   TEXT PRIMARY KEY,
                    capability    TEXT    NOT NULL,
                    model_id      TEXT    NOT NULL,
                    response_json TEXT    NOT NULL,
                    hit_count     INTEGER NOT NULL DEFAULT 0,
                    created_at    INTEGER NOT NULL,
                    expires_at    INTEGER NOT NULL
                );
                """)
            try db.execute(sql: "CREATE INDEX idx_cache_expiry ON response_cache(expires_at)")
        }
    }
}
