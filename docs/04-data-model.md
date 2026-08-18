# 04 — Data Model & Database Design

## 1. Storage layout

```
~/Library/Application Support/Praxis/
├── praxis.sqlite            main database (WAL mode)
├── praxis.sqlite-wal
├── praxis.sqlite-shm
├── vectors/
│   ├── chunks.f16           memory-mapped fp16 embedding matrix
│   └── chunks.index         row-id ↔ offset map
├── blobs/                   content-addressed originals, sha256 sharded
│   └── a3/f2/a3f2c8…pdf
├── models/                  Core ML embedding model(s)
├── prompts/                 versioned prompt templates (bundled + user overrides)
└── backups/
    ├── hourly/  daily/  weekly/
```

**Why embeddings live outside SQLite:** a 200k-chunk corpus at 384 dims fp16 is 153 MB. As
BLOBs, every similarity scan pulls them through SQLite's pager and page cache, competing
with hot metadata pages. As one memory-mapped file, the OS pages it in on demand, Accelerate
reads it with zero copy, and the SQLite cache stays small and hot. Vector rows are keyed by
`chunk.id`; a rebuild command regenerates the file from the DB if it's ever lost. See
[ADR-008](19-decision-log.md#adr-008-brute-force-vector-search-before-an-index).

## 2. Global conventions

| Convention | Rule |
|---|---|
| Primary keys | `INTEGER PRIMARY KEY` (rowid alias) internally; a `uuid TEXT UNIQUE` on user-visible entities for stable export/merge |
| Time | `INTEGER` Unix epoch **milliseconds**, UTC. Never local time, never strings |
| Booleans | `INTEGER` 0/1 |
| Enums | `TEXT` with a `CHECK` constraint — legible in `sqlite3`, and self-documenting |
| Soft delete | `deleted_at INTEGER NULL` on every user-deletable table; all reads filter it |
| Audit | `created_at`, `updated_at` on all mutable tables, maintained by triggers |
| JSON | `TEXT` validated with `CHECK (json_valid(col))`; used only for genuinely open-ended payloads |
| Naming | `snake_case`, singular table names |
| Foreign keys | `PRAGMA foreign_keys = ON`, always. Explicit `ON DELETE` on every FK |

**PRAGMAs at open:**

```sql
PRAGMA journal_mode   = WAL;
PRAGMA synchronous    = NORMAL;      -- FULL around critical transactions (see §9)
PRAGMA foreign_keys   = ON;
PRAGMA busy_timeout   = 5000;
PRAGMA cache_size     = -20000;      -- 20 MB page cache
PRAGMA mmap_size      = 268435456;   -- 256 MB
PRAGMA temp_store     = MEMORY;
PRAGMA wal_autocheckpoint = 1000;
PRAGMA auto_vacuum    = INCREMENTAL;
```

---

## 3. Entity-relationship overview

```mermaid
erDiagram
    DOMAIN  ||--o{ SKILL : contains
    SKILL   ||--o{ CONCEPT : has
    CONCEPT ||--o{ CONCEPT_EDGE : "prereq DAG"
    SKILL   ||--o{ ROADMAP : has
    ROADMAP ||--o{ ROADMAP_NODE : contains
    ROADMAP ||--o{ PLAN_DAY : schedules
    PLAN_DAY ||--o{ PLAN_ITEM : contains

    SKILL   ||--o{ SESSION : "studied in"
    SESSION ||--o{ SESSION_SEGMENT : "made of"
    SESSION ||--o{ SESSION_CHECKPOINT : "recovers via"
    SESSION ||--o{ ATTEMPT : records

    ITEM    ||--o{ ITEM_OPTION : offers
    ITEM    ||--o{ ITEM_CONCEPT : tests
    ITEM    ||--o{ ITEM_TEST : "verified by"
    ITEM    ||--o{ ATTEMPT : "answered in"
    CONCEPT ||--o{ ITEM_CONCEPT : "tested by"

    ATTEMPT ||--o| MISTAKE : "may produce"
    MISTAKE }o--|| MISTAKE_PATTERN : "clusters into"

    CONCEPT ||--o{ CARD : "memorised via"
    CARD    ||--o{ REVIEW : "reviewed in"
    ITEM    ||--o| CARD : "may back"

    CONCEPT ||--|| CONCEPT_MASTERY : "measured by"

    DOCUMENT ||--o{ DOC_VERSION : versions
    DOC_VERSION ||--o{ CHUNK : "split into"
    CHUNK   ||--o{ CHUNK_CONCEPT : "tagged with"
    CONCEPT ||--o{ CHUNK_CONCEPT : "grounded by"

    CONVERSATION ||--o{ MESSAGE : contains
    AI_JOB   ||--o{ AI_CALL : "executes as"
```

---

## 4. Schema — full DDL

### 4.1 Identity & configuration

```sql
CREATE TABLE profile (
    id           INTEGER PRIMARY KEY CHECK (id = 1),      -- singleton
    display_name TEXT    NOT NULL DEFAULT 'Me',
    timezone     TEXT    NOT NULL DEFAULT 'UTC',
    created_at   INTEGER NOT NULL,
    updated_at   INTEGER NOT NULL
);

CREATE TABLE setting (
    key        TEXT PRIMARY KEY,
    value_json TEXT    NOT NULL CHECK (json_valid(value_json)),
    updated_at INTEGER NOT NULL
);

-- Provider credentials live in the Keychain. This table holds only non-secret config.
CREATE TABLE provider (
    id             INTEGER PRIMARY KEY,
    kind           TEXT    NOT NULL CHECK (kind IN
                     ('ollama','lmstudio','gemini','openai_compatible','anthropic','coreml')),
    display_name   TEXT    NOT NULL,
    base_url       TEXT,
    keychain_ref   TEXT,                                   -- account name, never the secret
    enabled        INTEGER NOT NULL DEFAULT 1,
    priority       INTEGER NOT NULL DEFAULT 100,
    config_json    TEXT    NOT NULL DEFAULT '{}' CHECK (json_valid(config_json)),
    created_at     INTEGER NOT NULL,
    updated_at     INTEGER NOT NULL
);

CREATE TABLE model (
    id                 INTEGER PRIMARY KEY,
    provider_id        INTEGER NOT NULL REFERENCES provider(id) ON DELETE CASCADE,
    model_id           TEXT    NOT NULL,                   -- e.g. 'gemini-2.5-flash'
    tier               INTEGER NOT NULL CHECK (tier BETWEEN 0 AND 3),
    context_tokens     INTEGER NOT NULL,
    max_output_tokens  INTEGER NOT NULL,
    input_cost_per_mtok  REAL  NOT NULL DEFAULT 0,          -- USD per 1M tokens
    output_cost_per_mtok REAL  NOT NULL DEFAULT 0,
    supports_json_schema INTEGER NOT NULL DEFAULT 0,
    supports_streaming   INTEGER NOT NULL DEFAULT 1,
    supports_vision      INTEGER NOT NULL DEFAULT 0,
    is_local             INTEGER NOT NULL DEFAULT 0,
    enabled              INTEGER NOT NULL DEFAULT 1,
    UNIQUE (provider_id, model_id)
);
```

### 4.2 Knowledge structure

```sql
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

CREATE TABLE skill (
    id             INTEGER PRIMARY KEY,
    uuid           TEXT    NOT NULL UNIQUE,
    domain_id      INTEGER NOT NULL REFERENCES domain(id) ON DELETE RESTRICT,
    name           TEXT    NOT NULL,
    description    TEXT,
    goal           TEXT,                                    -- user's stated objective
    target_date    INTEGER,
    status         TEXT    NOT NULL DEFAULT 'active'
                     CHECK (status IN ('active','paused','completed','archived')),
    weekly_minutes_target INTEGER NOT NULL DEFAULT 300,
    diagnostic_done_at    INTEGER,
    last_studied_at       INTEGER,
    created_at     INTEGER NOT NULL,
    updated_at     INTEGER NOT NULL,
    deleted_at     INTEGER
);
CREATE INDEX idx_skill_domain ON skill(domain_id) WHERE deleted_at IS NULL;

CREATE TABLE concept (
    id             INTEGER PRIMARY KEY,
    uuid           TEXT    NOT NULL UNIQUE,
    skill_id       INTEGER NOT NULL REFERENCES skill(id) ON DELETE CASCADE,
    name           TEXT    NOT NULL,
    summary        TEXT,                                    -- one-line definition
    body_md        TEXT,                                    -- optional longer explanation
    difficulty_band TEXT   NOT NULL DEFAULT 'medium'
                      CHECK (difficulty_band IN ('easy','medium','hard','expert')),
    est_minutes    INTEGER NOT NULL DEFAULT 30,
    depth          INTEGER NOT NULL DEFAULT 0,              -- topological depth in the DAG
    origin         TEXT    NOT NULL DEFAULT 'ai'
                      CHECK (origin IN ('ai','user','import')),
    user_state     TEXT    NOT NULL DEFAULT 'normal'
                      CHECK (user_state IN ('normal','known','not_relevant','focus')),
    created_at     INTEGER NOT NULL,
    updated_at     INTEGER NOT NULL,
    deleted_at     INTEGER,
    UNIQUE (skill_id, name)
);
CREATE INDEX idx_concept_skill ON concept(skill_id, depth) WHERE deleted_at IS NULL;

CREATE TABLE concept_edge (
    id          INTEGER PRIMARY KEY,
    from_id     INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
    to_id       INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
    kind        TEXT    NOT NULL DEFAULT 'prerequisite'
                  CHECK (kind IN ('prerequisite','related','refines')),
    weight      REAL    NOT NULL DEFAULT 1.0,
    origin      TEXT    NOT NULL DEFAULT 'ai' CHECK (origin IN ('ai','user','import')),
    created_at  INTEGER NOT NULL,
    UNIQUE (from_id, to_id, kind),
    CHECK (from_id <> to_id)
);
CREATE INDEX idx_edge_to ON concept_edge(to_id, kind);
```

> **Acyclicity is enforced in application code, not by SQLite.** `GraphValidator.insert(edge:)`
> runs an incremental DFS before persisting; the AI-generated graph is validated as a whole
> and reported cycles are broken at the lowest-weight edge. `FR-KNW-05`.

### 4.3 Planning

```sql
CREATE TABLE roadmap (
    id           INTEGER PRIMARY KEY,
    skill_id     INTEGER NOT NULL REFERENCES skill(id) ON DELETE CASCADE,
    version      INTEGER NOT NULL DEFAULT 1,
    horizon_days INTEGER NOT NULL DEFAULT 30,
    generated_by TEXT,                                       -- model id
    prompt_version TEXT,
    rationale_md TEXT,                                       -- why this order — shown to user
    is_current   INTEGER NOT NULL DEFAULT 1,
    created_at   INTEGER NOT NULL
);

CREATE TABLE roadmap_node (
    id          INTEGER PRIMARY KEY,
    roadmap_id  INTEGER NOT NULL REFERENCES roadmap(id) ON DELETE CASCADE,
    concept_id  INTEGER REFERENCES concept(id) ON DELETE SET NULL,
    title       TEXT    NOT NULL,
    kind        TEXT    NOT NULL CHECK (kind IN ('learn','practice','project','assessment','review')),
    sort_order  INTEGER NOT NULL,
    est_minutes INTEGER NOT NULL DEFAULT 30,
    is_milestone INTEGER NOT NULL DEFAULT 0,
    status      TEXT    NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending','in_progress','done','skipped'))
);
CREATE INDEX idx_rnode_roadmap ON roadmap_node(roadmap_id, sort_order);

CREATE TABLE plan_day (
    id            INTEGER PRIMARY KEY,
    roadmap_id    INTEGER NOT NULL REFERENCES roadmap(id) ON DELETE CASCADE,
    date_key      INTEGER NOT NULL,                          -- yyyymmdd, local calendar
    planned_minutes INTEGER NOT NULL DEFAULT 0,
    actual_minutes  INTEGER NOT NULL DEFAULT 0,
    status        TEXT    NOT NULL DEFAULT 'planned'
                    CHECK (status IN ('planned','partial','done','missed','rest')),
    UNIQUE (roadmap_id, date_key)
);

CREATE TABLE plan_item (
    id           INTEGER PRIMARY KEY,
    plan_day_id  INTEGER NOT NULL REFERENCES plan_day(id) ON DELETE CASCADE,
    node_id      INTEGER REFERENCES roadmap_node(id) ON DELETE SET NULL,
    concept_id   INTEGER REFERENCES concept(id) ON DELETE SET NULL,
    kind         TEXT    NOT NULL CHECK (kind IN ('learn','practice','review','quiz','project','interview')),
    est_minutes  INTEGER NOT NULL DEFAULT 20,
    sort_order   INTEGER NOT NULL DEFAULT 0,
    status       TEXT    NOT NULL DEFAULT 'pending'
                   CHECK (status IN ('pending','done','skipped','deferred')),
    session_id   INTEGER REFERENCES session(id) ON DELETE SET NULL
);
```

### 4.4 Sessions

```sql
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
    focus_seconds    INTEGER NOT NULL DEFAULT 0,   -- app key-window time only
    state          TEXT    NOT NULL DEFAULT 'active'
                     CHECK (state IN ('active','paused','completed','abandoned','expired')),
    items_attempted  INTEGER NOT NULL DEFAULT 0,
    items_correct    INTEGER NOT NULL DEFAULT 0,
    mood_before      INTEGER CHECK (mood_before BETWEEN 1 AND 5),
    mood_after       INTEGER CHECK (mood_after BETWEEN 1 AND 5),
    recap_md         TEXT,
    created_at     INTEGER NOT NULL,
    updated_at     INTEGER NOT NULL
);
CREATE INDEX idx_session_started ON session(started_at DESC);
CREATE INDEX idx_session_skill   ON session(skill_id, started_at DESC);
CREATE INDEX idx_session_active  ON session(state) WHERE state IN ('active','paused');

CREATE TABLE session_segment (
    id            INTEGER PRIMARY KEY,
    session_id    INTEGER NOT NULL REFERENCES session(id) ON DELETE CASCADE,
    kind          TEXT    NOT NULL CHECK (kind IN
                    ('learn','example','practice','quiz','code','flashcard','recap')),
    sort_order    INTEGER NOT NULL,
    concept_id    INTEGER REFERENCES concept(id) ON DELETE SET NULL,
    started_at    INTEGER,
    ended_at      INTEGER,
    content_md    TEXT,                                      -- for learn/example segments
    state         TEXT NOT NULL DEFAULT 'pending'
                    CHECK (state IN ('pending','active','done','skipped'))
);
CREATE INDEX idx_segment_session ON session_segment(session_id, sort_order);

-- Crash recovery. One row per session, overwritten in place; cheap and bounded.
CREATE TABLE session_checkpoint (
    session_id    INTEGER PRIMARY KEY REFERENCES session(id) ON DELETE CASCADE,
    at            INTEGER NOT NULL,
    segment_index INTEGER NOT NULL DEFAULT 0,
    item_id       INTEGER REFERENCES item(id) ON DELETE SET NULL,
    draft_answer  TEXT,                                      -- in-progress typing
    elapsed_seconds INTEGER NOT NULL DEFAULT 0,
    focus_seconds   INTEGER NOT NULL DEFAULT 0,
    ui_state_json TEXT NOT NULL DEFAULT '{}' CHECK (json_valid(ui_state_json))
);
```

### 4.5 Items & attempts

```sql
CREATE TABLE item (
    id              INTEGER PRIMARY KEY,
    uuid            TEXT    NOT NULL UNIQUE,
    skill_id        INTEGER REFERENCES skill(id) ON DELETE CASCADE,
    kind            TEXT    NOT NULL CHECK (kind IN
                      ('mcq','multi_select','short_answer','long_answer','coding',
                       'debugging','system_design','practical_task','interview')),
    difficulty_band TEXT    NOT NULL CHECK (difficulty_band IN ('easy','medium','hard','expert')),
    elo_rating      REAL    NOT NULL DEFAULT 1200,
    elo_n           INTEGER NOT NULL DEFAULT 0,              -- attempts, for K decay
    prompt_md       TEXT    NOT NULL,
    answer_md       TEXT,                                     -- reference answer / solution
    explanation_md  TEXT,
    rubric_json     TEXT CHECK (rubric_json IS NULL OR json_valid(rubric_json)),
    language        TEXT,                                     -- for coding items
    starter_code    TEXT,
    time_limit_sec  INTEGER,

    -- provenance
    origin          TEXT    NOT NULL CHECK (origin IN ('ai','user','import')),
    model_id        TEXT,
    prompt_version  TEXT,
    gen_seed        TEXT,                                     -- idempotency key, FR-ITM-10
    source_name     TEXT,                                     -- e.g. 'Codeforces'
    source_url      TEXT,
    source_license  TEXT,

    -- verification
    verification    TEXT    NOT NULL DEFAULT 'unverified' CHECK (verification IN
                      ('unverified','self_consistent','cross_model','executed',
                       'user_confirmed','rejected')),
    verified_at     INTEGER,
    verify_notes    TEXT,

    -- lifecycle
    times_shown     INTEGER NOT NULL DEFAULT 0,
    last_shown_at   INTEGER,
    content_hash    TEXT NOT NULL,                            -- dedup across generations
    created_at      INTEGER NOT NULL,
    updated_at      INTEGER NOT NULL,
    deleted_at      INTEGER
);
CREATE UNIQUE INDEX idx_item_hash ON item(content_hash) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX idx_item_seed ON item(gen_seed) WHERE gen_seed IS NOT NULL;
CREATE INDEX idx_item_pool ON item(skill_id, verification, difficulty_band, last_shown_at)
    WHERE deleted_at IS NULL;

CREATE TABLE item_option (
    id         INTEGER PRIMARY KEY,
    item_id    INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
    sort_order INTEGER NOT NULL,
    body_md    TEXT    NOT NULL,
    is_correct INTEGER NOT NULL DEFAULT 0,
    rationale  TEXT                                            -- why this distractor is wrong
);

CREATE TABLE item_concept (
    item_id    INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
    concept_id INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
    weight     REAL    NOT NULL DEFAULT 1.0,
    PRIMARY KEY (item_id, concept_id)
);
CREATE INDEX idx_ic_concept ON item_concept(concept_id);

-- Executable verification for coding items (FR-ITM-06)
CREATE TABLE item_test (
    id         INTEGER PRIMARY KEY,
    item_id    INTEGER NOT NULL REFERENCES item(id) ON DELETE CASCADE,
    sort_order INTEGER NOT NULL,
    input      TEXT NOT NULL,
    expected   TEXT NOT NULL,
    is_hidden  INTEGER NOT NULL DEFAULT 0,
    timeout_ms INTEGER NOT NULL DEFAULT 2000
);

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
    is_correct      INTEGER,                                   -- NULL until graded
    score           REAL CHECK (score IS NULL OR (score >= 0 AND score <= 1)),
    grading_method  TEXT CHECK (grading_method IN ('exact','test_run','rubric_ai','self')),
    grader_model    TEXT,
    feedback_md     TEXT,
    confidence_pre  INTEGER CHECK (confidence_pre  BETWEEN 1 AND 5),
    confidence_post INTEGER CHECK (confidence_post BETWEEN 1 AND 5),
    hints_used      INTEGER NOT NULL DEFAULT 0,
    was_disputed    INTEGER NOT NULL DEFAULT 0,
    theta_before    REAL,                                      -- snapshot for reconstruction
    theta_after     REAL,
    created_at      INTEGER NOT NULL
);
CREATE INDEX idx_attempt_item    ON attempt(item_id, submitted_at DESC);
CREATE INDEX idx_attempt_session ON attempt(session_id);
CREATE INDEX idx_attempt_time    ON attempt(submitted_at DESC);
```

### 4.6 Spaced repetition (FSRS)

```sql
CREATE TABLE card (
    id            INTEGER PRIMARY KEY,
    uuid          TEXT    NOT NULL UNIQUE,
    concept_id    INTEGER REFERENCES concept(id) ON DELETE CASCADE,
    item_id       INTEGER REFERENCES item(id)    ON DELETE SET NULL,
    kind          TEXT    NOT NULL DEFAULT 'qa' CHECK (kind IN ('qa','cloze','item_ref')),
    front_md      TEXT    NOT NULL,
    back_md       TEXT    NOT NULL,
    cloze_json    TEXT CHECK (cloze_json IS NULL OR json_valid(cloze_json)),
    origin        TEXT    NOT NULL DEFAULT 'ai' CHECK (origin IN ('ai','user','import')),
    approved_at   INTEGER,                                     -- NULL = awaiting user review
    suspended     INTEGER NOT NULL DEFAULT 0,
    is_leech      INTEGER NOT NULL DEFAULT 0,

    -- FSRS state (denormalised for scheduler speed; fully reconstructible from `review`)
    fsrs_state       INTEGER NOT NULL DEFAULT 0
                       CHECK (fsrs_state IN (0,1,2,3)),        -- new/learning/review/relearning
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
);
CREATE INDEX idx_card_due ON card(due_at)
    WHERE deleted_at IS NULL AND suspended = 0 AND approved_at IS NOT NULL;
CREATE INDEX idx_card_concept ON card(concept_id) WHERE deleted_at IS NULL;

-- Immutable review log. Never updated. This is what makes FSRS optimisation possible later.
CREATE TABLE review (
    id               INTEGER PRIMARY KEY,
    card_id          INTEGER NOT NULL REFERENCES card(id) ON DELETE CASCADE,
    session_id       INTEGER REFERENCES session(id) ON DELETE SET NULL,
    reviewed_at      INTEGER NOT NULL,
    rating           INTEGER NOT NULL CHECK (rating BETWEEN 1 AND 4),  -- again/hard/good/easy
    duration_ms      INTEGER NOT NULL,
    state_before     INTEGER NOT NULL,
    stability_before REAL    NOT NULL,
    difficulty_before REAL   NOT NULL,
    elapsed_days     REAL    NOT NULL,
    stability_after  REAL    NOT NULL,
    difficulty_after REAL    NOT NULL,
    scheduled_days   INTEGER NOT NULL,
    retrievability   REAL                                       -- predicted R at review time
);
CREATE INDEX idx_review_card ON review(card_id, reviewed_at);
CREATE INDEX idx_review_time ON review(reviewed_at DESC);
```

### 4.7 Mistakes

```sql
CREATE TABLE mistake (
    id            INTEGER PRIMARY KEY,
    uuid          TEXT    NOT NULL UNIQUE,
    attempt_id    INTEGER NOT NULL REFERENCES attempt(id) ON DELETE CASCADE,
    concept_id    INTEGER REFERENCES concept(id) ON DELETE SET NULL,
    skill_id      INTEGER REFERENCES skill(id)   ON DELETE SET NULL,
    category      TEXT    NOT NULL CHECK (category IN
                    ('conceptual','procedural','careless','recall',
                     'time_management','misread','overconfidence')),
    subtype       TEXT,                                        -- free text, AI-assigned
    summary       TEXT    NOT NULL,                            -- "confused O(n log n) with O(n)"
    why_md        TEXT,                                        -- likely cause
    fix_md        TEXT,                                        -- how to avoid next time
    severity      INTEGER NOT NULL DEFAULT 2 CHECK (severity BETWEEN 1 AND 3),
    classified_by TEXT,                                        -- model id, or 'user'
    user_override INTEGER NOT NULL DEFAULT 0,                  -- FR-MIS-08: sticky
    pattern_id    INTEGER REFERENCES mistake_pattern(id) ON DELETE SET NULL,
    embedding_id  INTEGER,                                     -- row in the vector file
    dismissed_at  INTEGER,
    created_at    INTEGER NOT NULL
);
CREATE INDEX idx_mistake_concept ON mistake(concept_id, created_at DESC);
CREATE INDEX idx_mistake_pattern ON mistake(pattern_id, created_at DESC);
CREATE INDEX idx_mistake_cat     ON mistake(category, created_at DESC);

CREATE TABLE mistake_pattern (
    id             INTEGER PRIMARY KEY,
    uuid           TEXT    NOT NULL UNIQUE,
    skill_id       INTEGER REFERENCES skill(id) ON DELETE CASCADE,
    label          TEXT    NOT NULL,
    description_md TEXT,
    category       TEXT    NOT NULL,
    occurrences    INTEGER NOT NULL DEFAULT 0,
    first_seen_at  INTEGER NOT NULL,
    last_seen_at   INTEGER NOT NULL,
    trend          TEXT    NOT NULL DEFAULT 'unknown'
                     CHECK (trend IN ('unknown','improving','flat','worsening')),
    trend_n        INTEGER NOT NULL DEFAULT 0,                 -- FR-MIS-06 gate
    centroid_id    INTEGER,                                    -- vector row
    resolved_at    INTEGER,
    created_at     INTEGER NOT NULL,
    updated_at     INTEGER NOT NULL
);
```

### 4.8 Mastery & learner model

```sql
-- Projection. Rebuildable from attempt + review + event.
CREATE TABLE concept_mastery (
    concept_id        INTEGER PRIMARY KEY REFERENCES concept(id) ON DELETE CASCADE,
    theta             REAL    NOT NULL DEFAULT 1200,     -- Elo-scale ability
    theta_se          REAL    NOT NULL DEFAULT 400,      -- standard error; shrinks with n
    evidence_n        INTEGER NOT NULL DEFAULT 0,
    accuracy_30d      REAL,
    retention_est     REAL,                              -- mean R over the concept's cards
    coverage          REAL    NOT NULL DEFAULT 0,        -- fraction of subtopics probed
    last_practised_at INTEGER,
    mastery_score     REAL    NOT NULL DEFAULT 0,        -- 0..100 composite, see §7
    computed_at       INTEGER NOT NULL
);
CREATE INDEX idx_mastery_score ON concept_mastery(mastery_score);

-- The structured "what the AI believes about me" store. FR-LMD-*.
CREATE TABLE learner_trait (
    id            INTEGER PRIMARY KEY,
    key           TEXT    NOT NULL,                       -- 'prefers_analogies', 'peak_hour'
    scope         TEXT    NOT NULL DEFAULT 'global',      -- 'global' | 'skill:<uuid>'
    value_json    TEXT    NOT NULL CHECK (json_valid(value_json)),
    confidence    REAL    NOT NULL DEFAULT 0.3 CHECK (confidence BETWEEN 0 AND 1),
    evidence_n    INTEGER NOT NULL DEFAULT 0,
    source        TEXT    NOT NULL CHECK (source IN
                    ('observed','inferred','user_stated','user_edited')),
    pinned        INTEGER NOT NULL DEFAULT 0,             -- pinned traits never decay
    first_seen_at INTEGER NOT NULL,
    updated_at    INTEGER NOT NULL,
    deleted_at    INTEGER,
    UNIQUE (key, scope)
);

CREATE TABLE trait_evidence (
    id         INTEGER PRIMARY KEY,
    trait_id   INTEGER NOT NULL REFERENCES learner_trait(id) ON DELETE CASCADE,
    event_id   INTEGER REFERENCES event(id) ON DELETE SET NULL,
    note       TEXT NOT NULL,
    delta      REAL NOT NULL,                             -- contribution to the value
    at         INTEGER NOT NULL
);
CREATE INDEX idx_evidence_trait ON trait_evidence(trait_id, at DESC);
```

> **FR-LMD-02 is enforced in `MistakeRepository`, not by a trigger.** The rule is "a trait
> has at least one `trait_evidence` row by the end of the transaction", and SQLite has no
> deferred triggers: an `AFTER INSERT` trigger on `learner_trait` fires before any evidence
> row can reference the trait's own id, so the only trigger writable here would reject every
> insert including the correct ones. `upsertTrait(_:evidence:)` takes the evidence as a
> non-optional argument and writes both in one transaction; there is no trait-only insert to
> call. `MistakeRepositoryTests` asserts the invariant over the table rather than the API, so
> a second writer is caught too. No unsourced beliefs.

### 4.9 Knowledge base

```sql
CREATE TABLE document (
    id             INTEGER PRIMARY KEY,
    uuid           TEXT    NOT NULL UNIQUE,
    title          TEXT    NOT NULL,
    original_name  TEXT    NOT NULL,
    uti            TEXT    NOT NULL,                      -- UTType identifier
    byte_size      INTEGER NOT NULL,
    sha256         TEXT    NOT NULL,                      -- blob store key
    page_count     INTEGER,
    language       TEXT,
    privacy        TEXT    NOT NULL DEFAULT 'normal'
                     CHECK (privacy IN ('normal','private')),   -- NFR-SEC-04
    summary_md     TEXT,
    import_state   TEXT    NOT NULL DEFAULT 'pending' CHECK (import_state IN
                     ('pending','extracting','chunking','embedding','ready','failed')),
    error_message  TEXT,
    imported_at    INTEGER NOT NULL,
    updated_at     INTEGER NOT NULL,
    deleted_at     INTEGER
);
CREATE INDEX idx_doc_sha ON document(sha256);

CREATE TABLE doc_version (
    id          INTEGER PRIMARY KEY,
    document_id INTEGER NOT NULL REFERENCES document(id) ON DELETE CASCADE,
    version     INTEGER NOT NULL,
    text_md     TEXT,                                     -- normalised extraction
    extractor   TEXT NOT NULL,                            -- 'pdfkit' | 'vision-ocr' | ...
    created_at  INTEGER NOT NULL,
    UNIQUE (document_id, version)
);

CREATE TABLE chunk (
    id             INTEGER PRIMARY KEY,
    doc_version_id INTEGER NOT NULL REFERENCES doc_version(id) ON DELETE CASCADE,
    sort_order     INTEGER NOT NULL,
    text           TEXT    NOT NULL,
    token_count    INTEGER NOT NULL,
    heading_path   TEXT,                                  -- 'Ch 3 › Trees › Traversal'
    page_from      INTEGER,
    page_to        INTEGER,
    kind           TEXT NOT NULL DEFAULT 'prose'
                     CHECK (kind IN ('prose','code','table','list','caption')),
    embedding_row  INTEGER,                               -- offset into vectors/chunks.f16
    content_hash   TEXT NOT NULL
);
CREATE INDEX idx_chunk_docv ON chunk(doc_version_id, sort_order);

CREATE VIRTUAL TABLE chunk_fts USING fts5(
    text,
    heading_path,
    content='chunk',
    content_rowid='id',
    tokenize='porter unicode61 remove_diacritics 2'
);
-- Kept in sync by AFTER INSERT/UPDATE/DELETE triggers on `chunk`.

CREATE TABLE chunk_concept (
    chunk_id   INTEGER NOT NULL REFERENCES chunk(id)   ON DELETE CASCADE,
    concept_id INTEGER NOT NULL REFERENCES concept(id) ON DELETE CASCADE,
    weight     REAL NOT NULL DEFAULT 1.0,
    origin     TEXT NOT NULL DEFAULT 'ai' CHECK (origin IN ('ai','user')),
    PRIMARY KEY (chunk_id, concept_id)
);

CREATE TABLE annotation (
    id          INTEGER PRIMARY KEY,
    chunk_id    INTEGER NOT NULL REFERENCES chunk(id) ON DELETE CASCADE,
    body_md     TEXT NOT NULL,
    color       TEXT,
    created_at  INTEGER NOT NULL,
    deleted_at  INTEGER
);

-- Curated external practice sources. Links always; content only where licensing permits.
CREATE TABLE resource (
    id           INTEGER PRIMARY KEY,
    uuid         TEXT NOT NULL UNIQUE,
    title        TEXT NOT NULL,
    url          TEXT,
    source_name  TEXT NOT NULL,
    kind         TEXT NOT NULL CHECK (kind IN ('problem','article','video','doc','course','repo')),
    difficulty   TEXT,
    tags_json    TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(tags_json)),
    license      TEXT,
    content_md   TEXT,                                    -- populated only for open licences
    fetched_at   INTEGER,
    created_at   INTEGER NOT NULL,
    deleted_at   INTEGER
);

CREATE TABLE resource_concept (
    resource_id INTEGER NOT NULL REFERENCES resource(id) ON DELETE CASCADE,
    concept_id  INTEGER NOT NULL REFERENCES concept(id)  ON DELETE CASCADE,
    PRIMARY KEY (resource_id, concept_id)
);
```

### 4.10 AI orchestration

```sql
CREATE TABLE conversation (
    id          INTEGER PRIMARY KEY,
    uuid        TEXT NOT NULL UNIQUE,
    title       TEXT,
    skill_id    INTEGER REFERENCES skill(id)   ON DELETE SET NULL,
    session_id  INTEGER REFERENCES session(id) ON DELETE SET NULL,
    mode        TEXT NOT NULL DEFAULT 'tutor'
                  CHECK (mode IN ('tutor','coach','interviewer','reviewer','partner','freeform')),
    created_at  INTEGER NOT NULL,
    updated_at  INTEGER NOT NULL,
    deleted_at  INTEGER
);

CREATE TABLE message (
    id              INTEGER PRIMARY KEY,
    conversation_id INTEGER NOT NULL REFERENCES conversation(id) ON DELETE CASCADE,
    role            TEXT NOT NULL CHECK (role IN ('system','user','assistant','tool')),
    content_md      TEXT NOT NULL,
    citations_json  TEXT CHECK (citations_json IS NULL OR json_valid(citations_json)),
    model_id        TEXT,
    prompt_version  TEXT,
    tokens_in       INTEGER,
    tokens_out      INTEGER,
    cost_usd        REAL,
    created_at      INTEGER NOT NULL
);
CREATE INDEX idx_msg_conv ON message(conversation_id, created_at);

-- The durable outbox. Survives quit, crash, and offline. FR-AIO-05.
CREATE TABLE ai_job (
    id            INTEGER PRIMARY KEY,
    uuid          TEXT NOT NULL UNIQUE,
    capability    TEXT NOT NULL,
    payload_json  TEXT NOT NULL CHECK (json_valid(payload_json)),
    priority      INTEGER NOT NULL DEFAULT 50,        -- lower = sooner
    state         TEXT NOT NULL DEFAULT 'queued' CHECK (state IN
                    ('queued','running','succeeded','failed','deferred','cancelled','dead')),
    attempts      INTEGER NOT NULL DEFAULT 0,
    max_attempts  INTEGER NOT NULL DEFAULT 4,
    next_attempt_at INTEGER,
    idempotency_key TEXT UNIQUE,
    requires_network INTEGER NOT NULL DEFAULT 1,
    result_json   TEXT CHECK (result_json IS NULL OR json_valid(result_json)),
    error_message TEXT,
    created_at    INTEGER NOT NULL,
    updated_at    INTEGER NOT NULL
);
CREATE INDEX idx_job_ready ON ai_job(state, priority, next_attempt_at);

-- Every model invocation. Cost, latency, reproducibility. FR-AIO-07.
CREATE TABLE ai_call (
    id             INTEGER PRIMARY KEY,
    job_id         INTEGER REFERENCES ai_job(id) ON DELETE SET NULL,
    capability     TEXT NOT NULL,
    provider_kind  TEXT NOT NULL,
    model_id       TEXT NOT NULL,
    tier           INTEGER NOT NULL,
    prompt_version TEXT NOT NULL,
    prompt_hash    TEXT NOT NULL,
    tokens_in      INTEGER NOT NULL DEFAULT 0,
    tokens_out     INTEGER NOT NULL DEFAULT 0,
    cached_tokens  INTEGER NOT NULL DEFAULT 0,
    cost_usd       REAL    NOT NULL DEFAULT 0,
    latency_ms     INTEGER NOT NULL DEFAULT 0,
    ttft_ms        INTEGER,
    outcome        TEXT NOT NULL CHECK (outcome IN
                     ('ok','schema_error','repaired','timeout','rate_limited',
                      'provider_error','cancelled','budget_blocked')),
    egress_classes TEXT NOT NULL DEFAULT '[]' CHECK (json_valid(egress_classes)),  -- NFR-SEC-05
    at             INTEGER NOT NULL
);
CREATE INDEX idx_call_time ON ai_call(at DESC);
CREATE INDEX idx_call_cost ON ai_call(at, cost_usd);

CREATE TABLE response_cache (
    prompt_hash  TEXT PRIMARY KEY,
    capability   TEXT NOT NULL,
    model_id     TEXT NOT NULL,
    response_json TEXT NOT NULL,
    hit_count    INTEGER NOT NULL DEFAULT 0,
    created_at   INTEGER NOT NULL,
    expires_at   INTEGER NOT NULL
);
```

### 4.11 Events, rollups, operations

```sql
CREATE TABLE event (
    id             INTEGER PRIMARY KEY,
    at             INTEGER NOT NULL,
    kind           TEXT    NOT NULL,
    skill_id       INTEGER,
    concept_id     INTEGER,
    session_id     INTEGER,
    item_id        INTEGER,
    card_id        INTEGER,
    payload_json   TEXT    NOT NULL DEFAULT '{}' CHECK (json_valid(payload_json)),
    schema_version INTEGER NOT NULL DEFAULT 1
) STRICT;
CREATE INDEX idx_event_at   ON event(at DESC);
CREATE INDEX idx_event_kind ON event(kind, at DESC);
CREATE INDEX idx_event_skill ON event(skill_id, at DESC);
```

> No foreign keys on `event` — deliberately. The journal must survive deletion of what it
> describes; that's the point of history. IDs are soft references.

```sql
CREATE TABLE daily_rollup (
    date_key         INTEGER NOT NULL,                     -- yyyymmdd local
    skill_id         INTEGER NOT NULL DEFAULT 0,           -- 0 = all skills
    sessions         INTEGER NOT NULL DEFAULT 0,
    study_seconds    INTEGER NOT NULL DEFAULT 0,
    focus_seconds    INTEGER NOT NULL DEFAULT 0,
    items_attempted  INTEGER NOT NULL DEFAULT 0,
    items_correct    INTEGER NOT NULL DEFAULT 0,
    reviews_done     INTEGER NOT NULL DEFAULT 0,
    reviews_correct  INTEGER NOT NULL DEFAULT 0,
    cards_created    INTEGER NOT NULL DEFAULT 0,
    mistakes         INTEGER NOT NULL DEFAULT 0,
    concepts_touched INTEGER NOT NULL DEFAULT 0,
    cost_usd         REAL    NOT NULL DEFAULT 0,
    computed_at      INTEGER NOT NULL,
    PRIMARY KEY (date_key, skill_id)
);

CREATE TABLE streak (
    id             INTEGER PRIMARY KEY CHECK (id = 1),
    current_days   INTEGER NOT NULL DEFAULT 0,
    longest_days   INTEGER NOT NULL DEFAULT 0,
    last_active_key INTEGER,
    freezes_left   INTEGER NOT NULL DEFAULT 2               -- grace days per month
);

-- Undo/redo journal. Survives relaunch, unlike UndoManager. FR-DAT-01/03.
CREATE TABLE change_log (
    id           INTEGER PRIMARY KEY,
    group_uuid   TEXT    NOT NULL,                          -- one user action = one group
    label        TEXT    NOT NULL,                          -- "Delete concept 'Heaps'"
    table_name   TEXT    NOT NULL,
    row_id       INTEGER NOT NULL,
    operation    TEXT    NOT NULL CHECK (operation IN ('insert','update','delete')),
    before_json  TEXT CHECK (before_json IS NULL OR json_valid(before_json)),
    after_json   TEXT CHECK (after_json  IS NULL OR json_valid(after_json)),
    at           INTEGER NOT NULL,
    undone_at    INTEGER
);
CREATE INDEX idx_change_group ON change_log(group_uuid, id);
CREATE INDEX idx_change_time  ON change_log(at DESC);

CREATE TABLE backup_record (
    id            INTEGER PRIMARY KEY,
    path          TEXT    NOT NULL,
    kind          TEXT    NOT NULL CHECK (kind IN ('hourly','daily','weekly','manual','pre_migration')),
    byte_size     INTEGER NOT NULL,
    sha256        TEXT    NOT NULL,
    schema_version INTEGER NOT NULL,
    verified      INTEGER NOT NULL DEFAULT 0,               -- FR-DAT-05
    created_at    INTEGER NOT NULL
);
```

---

## 5. Indexing strategy

Indexes are chosen from the actual query set, not speculatively. The eight queries that
matter:

| # | Query | Index used |
|---|---|---|
| Q1 | Today's due cards | `idx_card_due` (partial: excludes suspended/unapproved) |
| Q2 | Candidate item pool for a concept at a difficulty | `idx_item_pool` + `idx_ic_concept` |
| Q3 | Recent attempts for a concept | `idx_attempt_item` joined via `item_concept` |
| Q4 | Mistake patterns for a skill, by recency | `idx_mistake_pattern` |
| Q5 | Daily rollup range for charts | `daily_rollup` PK |
| Q6 | Hybrid search | `chunk_fts` (BM25) + mmap vector scan |
| Q7 | Next runnable job | `idx_job_ready` |
| Q8 | Cost this month | `idx_call_cost` |

**Partial indexes everywhere they apply** (`WHERE deleted_at IS NULL`) — they're smaller,
stay in cache, and encode the soft-delete rule into the physical schema.

`ANALYZE` is run after migrations and monthly, so SQLite's query planner has real statistics
rather than guesses.

---

## 6. Migrations

GRDB `DatabaseMigrator`, forward-only, each migration a named closure in a registry:

```swift
migrator.registerMigration("v001_foundation")     { db in ... }
migrator.registerMigration("v002_fsrs")           { db in ... }
migrator.registerMigration("v003_knowledge_base") { db in ... }
```

Rules:

1. **Forward-only.** No down-migrations. Rollback is restore-from-backup.
2. **Automatic pre-migration backup** (`kind='pre_migration'`), verified before the migration
   runs. If migration fails, the app restores automatically and reports.
3. **`eraseDatabaseOnSchemaChange` is only ever enabled in DEBUG builds.**
4. **Every migration ships with a fixture test**: a checked-in database at version N−1 is
   migrated to N in CI and asserted on. `NFR-REL-05`.
5. Data migrations that call the AI (e.g. re-embedding after a model change) are **jobs, not
   migrations** — they run in the background after launch with progress UI.

---

## 7. Derived value definitions

These are the formulas behind every number the UI shows. They live in `LearningCore` as pure
functions with unit tests, and are documented here so the UI can explain itself (`FR-ANL-05`).

**Ability (θ)** — Elo, per concept.

```
E      = 1 / (1 + 10^((D_item − θ) / 400))
θ'     = θ + K_θ · (S − E)          S ∈ {0, 1} or partial credit ∈ [0,1]
D'     = D + K_D · (E − S)
K_θ    = 48 / (1 + n_θ / 25)        decays with evidence
K_D    = 24 / (1 + n_D / 40)
θ_se   = 400 / sqrt(1 + n_θ)        displayed as a confidence band
```

Items are seeded from their declared band: easy 900, medium 1200, hard 1500, expert 1800.
Attempts with hints used contribute at reduced weight (`S × 0.6^hints`).

**Retrievability (FSRS)** — probability of recall at elapsed time `t` days:

```
R(t, S) = (1 + F · t / S) ^ D_decay      F = 19/81,  D_decay = −0.5
```

**Mastery score** — the composite shown on concept cards, 0–100:

```
mastery = 100 × ( 0.45 · norm(θ)
                + 0.30 · retention
                + 0.15 · coverage
                + 0.10 · recency )

norm(θ)   = clamp((θ − 800) / 1000, 0, 1)
retention = mean R(now) over the concept's approved cards, 0 if none
coverage  = distinct subtopics probed / total subtopics, capped at 1
recency   = exp(−days_since_practice / 45)
```

The UI **always shows the four components alongside the composite** (Principle 3). A single
opaque 0–100 number is exactly the kind of thing that erodes trust the first time it
disagrees with your gut.

**Learning velocity** — concepts reaching mastery ≥ 70 per 10 focused hours, over a trailing
28-day window. Suppressed below 5 concepts (`FR-ANL-06`).

**Consistency** — proportion of the last 28 days with ≥ 1 completed session, not a raw streak.
Streaks reward not-breaking-chains; consistency measures the actual behaviour.

**Calibration** — mean(`confidence_pre` normalised) − mean(`is_correct`), over the trailing
100 confidence-rated attempts. Positive = overconfident.

---

## 8. Data volume projections

Five years of daily use (1 session/day, 20 items/session, plus a 2,000-document library):

| Table | Rows @ 5y | Bytes/row | Total |
|---|---:|---:|---:|
| `event` | 275,000 | 300 | 82 MB |
| `attempt` | 36,500 | 400 | 15 MB |
| `review` | 120,000 | 120 | 14 MB |
| `item` | 25,000 | 1,800 | 45 MB |
| `card` | 15,000 | 600 | 9 MB |
| `mistake` | 9,000 | 700 | 6 MB |
| `chunk` | 200,000 | 1,200 | 240 MB |
| `chunk_fts` | — | — | ~120 MB |
| `ai_call` | 60,000 | 300 | 18 MB |
| **SQLite total** | | | **≈ 550 MB** |
| `vectors/chunks.f16` | 200,000 × 384 × 2 B | | **153 MB** |
| `blobs/` | user documents | | variable |

Comfortably within SQLite's competence. No sharding, no archival tier, no partitioning
needed. `NFR-PRF-12`'s 250 MB target excludes the knowledge base, which is user-controlled.

---

## 9. Durability & crash safety

`synchronous = NORMAL` under WAL is safe against application crashes and loses at most
recent transactions on power loss. That's the right default for throughput. But three
transaction classes are wrapped in `synchronous = FULL`:

1. Attempt submission (the user's actual work)
2. Review rating (the irreplaceable FSRS log)
3. Session checkpoint on segment transition

Everything else — provisioning, rollups, cache writes, embeddings — is regenerable and runs
at `NORMAL`.

Additional measures:

- WAL checkpointed (`TRUNCATE`) on `applicationWillTerminate` and on backgrounding.
- `PRAGMA integrity_check` on launch if the previous run didn't exit cleanly (tracked by a
  `clean_shutdown` flag in `setting`).
- Blob writes are atomic: write to `tmp/`, `fsync`, then `rename()`.
- Backups use SQLite's online backup API, never a file copy of a live WAL database.

---

## 10. Known weaknesses in this schema

Stated honestly, with the intended response.

1. **`concept_mastery` is a projection but is written on the hot path.** If projection logic
   changes, historical values are recomputed — fine — but a bug there silently corrupts
   what the user sees until rebuild. *Mitigation:* a checksum comparison between the stored
   projection and an on-demand recompute, run weekly and surfaced in Diagnostics.

2. **`item.content_hash` uniqueness will cause generation retries to appear as failures.**
   Two independently generated items with identical text collide. *Mitigation:* the
   generator treats a collision as a cache hit (reuse the existing item), not an error.

3. **Elo at small n is noisy.** With 5 attempts on a concept, θ swings wildly. *Mitigation:*
   `theta_se` is displayed as a band, and mastery is suppressed below `evidence_n = 8`.
   Longer term this wants a proper Bayesian/IRT treatment — see
   [Future Enhancements](18-future-enhancements.md).

4. **No table-level encryption.** The DB is protected by FileVault and the sandbox only.
   A deliberate trade-off — see [Security § 3](14-security.md#3-data-at-rest).

5. **`chunk_fts` doubles knowledge-base storage.** Accepted: 120 MB for instant keyword
   search is a good trade. `optimize` is run after bulk imports to compact it.

6. **The event journal has no retention policy by default.** It will grow forever. That is
   intentional (the whole point is longitudinal data), but a purge tool exists for events
   older than N years should it ever matter.
