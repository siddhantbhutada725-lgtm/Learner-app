# 03 — System Architecture

## 1. Architectural summary

Praxis is a **single-process, local-first macOS application** built as a layered modular
monolith. It uses one out-of-process component (a local inference server) and optional
outbound HTTPS to model providers.

Four ideas drive the whole design:

1. **The database is the system of record.** Everything else — view state, caches, AI
   outputs, rollups, indexes — is derived and can be discarded and rebuilt.
2. **An append-only event journal underlies all analytics.** Domain tables hold current
   state; the `event` table holds history. Any metric can be recomputed from scratch, and
   new metrics can be invented retroactively over historical data.
3. **AI is a plug-in service at the edge, never in the core.** The domain layer has no idea
   models exist. This is what lets models be swapped for a decade without touching pedagogy.
4. **One-way dependencies.** Features depend on core abstractions, never on each other, and
   never in reverse. This is enforced by the package graph, not by discipline.

---

## 2. Layer diagram

```mermaid
flowchart TB
    subgraph P["Presentation — SwiftUI"]
        V["Views (stateless)"]
        VM["ViewModels — @Observable, @MainActor"]
    end
    subgraph A["Application — use cases"]
        UC["Interactors / Services<br/>SessionService · SchedulerService<br/>DiagnosticService · TutorService"]
        UN["UndoCoordinator"]
    end
    subgraph D["Domain — LearningCore (pure Swift, no I/O)"]
        M["Entities & Value Types"]
        AL["Algorithms<br/>FSRS · Elo · Mastery · Interleaver<br/>Chunker · PlanBuilder"]
        PR["Repository & Service Protocols"]
    end
    subgraph I["Infrastructure"]
        DB["Persistence — GRDB/SQLite"]
        AI["AIKit — router · providers · job queue"]
        RT["Retrieval — embeddings · hybrid index"]
        IN["Ingestion — parsers · pipeline"]
        SYS["Platform — Keychain · Notifications<br/>FileCoordination · Network"]
    end

    V --> VM --> UC
    UC --> AL
    UC --> PR
    UN --> PR
    PR -.implemented by.-> DB
    PR -.implemented by.-> AI
    PR -.implemented by.-> RT
    PR -.implemented by.-> IN
    PR -.implemented by.-> SYS
    AI --> DB
    RT --> DB
    IN --> RT
```

**The dependency rule:** arrows point inward. `LearningCore` imports nothing but
`Foundation`. Infrastructure implements protocols that `LearningCore` declares. This is
Clean Architecture's dependency inversion, applied only where it pays for itself.

---

## 3. Package graph

Local SwiftPM packages inside the repo, wired into one Xcode project.

```
                        ┌──────────────┐
                        │   AppShell   │  composition root, DI, windows, commands
                        └──────┬───────┘
             ┌─────────────────┼─────────────────┐
             ▼                 ▼                 ▼
      ┌────────────┐   ┌──────────────┐   ┌─────────────┐
      │ Feature_*  │   │ DesignSystem │   │  Analytics  │
      │ (9 targets)│   └──────┬───────┘   └──────┬──────┘
      └─────┬──────┘          │                  │
            └────────┬────────┴──────────────────┘
                     ▼
   ┌───────────┬─────────────┬────────────┬────────────┐
   │Persistence│    AIKit    │ Retrieval  │ Ingestion  │
   └─────┬─────┴──────┬──────┴─────┬──────┴─────┬──────┘
         └────────────┴────────────┴────────────┘
                            ▼
                    ┌────────────────┐
                    │  LearningCore  │  ← imports only Foundation
                    └────────────────┘
```

| Package | Responsibility | May import |
|---|---|---|
| **LearningCore** | Entities, value types, all pedagogy algorithms, repository protocols. Pure, synchronous, deterministic, exhaustively unit-tested. | Foundation |
| **Persistence** | GRDB setup, migrations, repository implementations, `ValueObservation` streams, backup/restore, undo journal. | LearningCore, GRDB |
| **AIKit** | Capability definitions, prompt registry, model router, provider adapters, durable job queue, cost ledger, output validation, eval runner. | LearningCore, Persistence |
| **Retrieval** | Embedding (Core ML), vector store, FTS5 integration, hybrid search, reranking. | LearningCore, Persistence |
| **Ingestion** | File type detection, parsers (PDF/DOCX/CSV/code/ZIP), OCR, normalisation, chunking, import pipeline. | LearningCore, Retrieval, Persistence |
| **Analytics** | Event→rollup projections, metric definitions, statistical guards, chart data preparation. | LearningCore, Persistence |
| **DesignSystem** | Tokens (colour, type, spacing, motion), primitives, chart components, markdown renderer, code editor. | — (SwiftUI only) |
| **Feature_\*** | One target per area: Today, Skills, Session, Review, Mistakes, Library, Insights, Chat, Settings. Views + ViewModels + feature-local services. | LearningCore, DesignSystem, and *protocols only* from infra |
| **AppShell** | Composition root: builds the DI container, owns the window group, menu commands, app lifecycle, routing between features. | everything |
| **TestSupport** | Fakes, fixtures, in-memory DB builder, deterministic clock, golden-set loaders. | everything (test-only) |

**Why feature targets can't import each other:** cross-feature navigation goes through a
`Router` protocol declared in `LearningCore` and implemented in `AppShell`. Feature A asks
the router to show "concept 42"; it never knows Feature B exists. This is the single most
valuable structural constraint in the project — it's what keeps the app from becoming a
ball of mud at month nine.

---

## 4. Runtime & process model

```
┌──────────────────────────────────────────────────────────────────────┐
│  Praxis.app (single process)                                         │
│                                                                      │
│  MainActor ─────────── UI, ViewModels, user input                    │
│                                                                      │
│  actor DatabaseWriter ─ serialized writes (GRDB DatabaseQueue)        │
│  DatabasePool ───────── concurrent reads (WAL, N readers)             │
│  actor AIJobQueue ───── durable job execution, bounded concurrency    │
│  actor QuotaLedger ──── free-tier quota windows, $0 gate              │
│  actor EmbeddingEngine  Core ML batch inference (ANE)                 │
│  actor IngestPipeline ─ file parsing, bounded parallelism             │
│  TaskGroup ──────────── per-import, per-generation fan-out            │
└──────────────────────────────────────────────────────────────────────┘
        │                             │                    │
        ▼ HTTP(localhost)             ▼ HTTPS               ▼ file I/O
┌────────────────┐          ┌──────────────────┐   ┌──────────────────┐
│ Ollama / LM    │          │ Gemini · DeepSeek│   │ ~/Library/       │
│ Studio         │          │ Groq · OpenAI    │   │ Application      │
│ (user-managed) │          │ Anthropic        │   │ Support/Praxis   │
└────────────────┘          └──────────────────┘   └──────────────────┘
```

**Concurrency model — Swift 6 strict concurrency, full language mode.**

- ViewModels are `@MainActor @Observable` classes. Views are structs that read them.
- Domain types are `Sendable` value types. `LearningCore` is entirely synchronous and pure,
  making it trivially thread-safe and trivially testable.
- Infrastructure components are `actor`s. All cross-actor payloads are `Sendable`.
- **No completion handlers, no Combine.** `async/await` + `AsyncSequence` throughout.
  Database change streams surface as `AsyncStream` wrapping GRDB `ValueObservation`.
- Cancellation is honoured everywhere: a cancelled `Task` must stop an in-flight AI request
  (`URLSession` task cancel) and stop billing.

**Why local inference is out-of-process (Ollama) rather than in-process (MLX Swift):**
a 7B model in-process adds 4–8 GB to the app's resident set and makes the app's memory
profile hostage to model choice. Out-of-process, the OS can page and evict the model
independently, Ollama handles model lifecycle and quantisation, and the app's own footprint
stays under the 180 MB budget. The cost is an external dependency the user must install and
an HTTP hop (~1 ms). Clear win. An MLX in-process adapter remains implementable behind the
same protocol if that ever changes — see [ADR-007](19-decision-log.md#adr-007-out-of-process-local-inference-ollama).

---

## 5. Data flow: a complete practice loop

This is the hot path. Everything else is a variation of it.

```mermaid
sequenceDiagram
    participant U as User
    participant VM as SessionViewModel
    participant SS as SessionService
    participant SEL as ItemSelector (pure)
    participant DB as Repositories
    participant Q as AIJobQueue
    participant EV as EventJournal

    U->>VM: Start session
    VM->>SS: begin(skill, minutes)
    SS->>DB: open session row + checkpoint
    SS->>EV: session_started
    SS->>SEL: next(θ, dueCards, coverage, history)
    SEL-->>SS: item (from local pool)
    Note over SS,Q: pool low? enqueue generation<br/>(async, never blocks the user)
    SS-->>VM: present item
    U->>VM: answer + confidence
    VM->>SS: submit(answer)
    SS->>DB: attempt row (durable, immediate)
    SS->>EV: item_attempted
    alt objective item
        SS->>SEL: grade locally (exact/test-run)
    else free text
        SS->>Q: grade job (streamed, tier-routed)
    end
    SS->>DB: update Elo(item), θ(concept)
    opt incorrect
        SS->>DB: mistake row
        SS->>Q: classify mistake (deferrable)
    end
    SS->>DB: FSRS update for linked cards
    SS-->>VM: feedback + next item
    U->>VM: end session
    SS->>EV: session_ended
    SS->>Q: recap + card generation
```

**The critical property:** the user's next item never waits on a network call. Items are
drawn from a locally-stocked pool; generation refills the pool in the background. If
generation is impossible (offline, no budget), the pool drains gracefully and the session
falls back to review items and previously-seen items with variation.

---

## 6. Event journal — the analytical backbone

Every meaningful action appends one immutable row to `event`:

```
event(id, at, kind, actor, skill_id?, concept_id?, session_id?, item_id?,
      payload_json, schema_version)
```

Rules:

- **Append-only.** No updates, no deletes (except purge beyond a retention horizon, which
  is off by default).
- **Self-describing.** `payload_json` carries a `schema_version` so old events remain
  interpretable after the app evolves.
- **All rollups are projections.** `daily_rollup`, `weekly_rollup`, `concept_mastery`,
  `mistake_pattern` are caches. A `Tools/rebuild-projections` command drops and recomputes
  them from `event` + core tables.

Why this matters concretely: in year two you will want a metric you didn't think of in year
one — "accuracy on hard items within 20 minutes of session start", say. With an event
journal that's a query over existing history. Without it, that metric starts collecting
data the day you write it, and you've lost two years.

Cost: roughly 200–400 bytes per event, ~150 events per active day → **~20 MB/year**.
Trivially affordable.

---

## 7. Dependency injection

Constructor injection through a single container built in `AppShell`. No service locator,
no property-wrapper magic, no third-party DI framework.

```swift
// AppShell/Composition/AppEnvironment.swift
@MainActor
struct AppEnvironment {
    let sessions: any SessionRepository
    let items: any ItemRepository
    let cards: any CardRepository
    let concepts: any ConceptRepository
    let mistakes: any MistakeRepository
    let events: any EventJournal
    let ai: any AIGateway
    let search: any SearchService
    let ingest: any IngestService
    let undo: UndoCoordinator
    let clock: any Clock
    let router: any Router

    static func live() throws -> AppEnvironment { /* real implementations */ }
    static func preview() -> AppEnvironment      { /* in-memory fakes */ }
}
```

Injected into the view tree via `.environment(env)`. ViewModels receive exactly the
protocols they need — not the whole environment — so their tests need only two or three
fakes.

**`Clock` is injected everywhere.** Every scheduler, decay function, streak calculation, and
TTL takes time from the injected clock. This makes "what does the review queue look like 90
days from now" a *test*, not a guess. Non-negotiable for an app whose core algorithm is
time-based.

---

## 8. Error handling

Three tiers, each with a defined destination:

| Tier | Example | Handling |
|---|---|---|
| **Expected** | Provider rate-limited, offline, file unparseable | Typed error, handled at the use-case boundary, degraded path taken, inline non-modal notice |
| **Recoverable** | Schema validation failure, corrupt cache, malformed AI JSON | Repair pass → retry → escalate tier → user-visible failure with a retry affordance |
| **Fatal** | DB corruption, migration failure | Halt writes, snapshot diagnostics, offer restore-from-backup at launch |

No `try!`, no force unwraps outside of tests and genuinely-impossible invariants documented
with a comment. Errors carry context (`OSLog` + a structured `AppError` with a `context`
dictionary) so a log line is enough to reconstruct what happened.

---

## 9. Logging & observability

- `OSLog` with one subsystem (`com.sidhant.praxis`) and per-package categories.
- `OSSignposter` intervals around: launch phases, DB queries > 5 ms, AI calls, embedding
  batches, ingest stages, view body evaluations in hot lists.
- An in-app **Diagnostics** pane (Settings → Diagnostics): recent AI calls with cost and
  latency, job queue state, DB size and table row counts, index health, last backup, egress
  log.
- **Privacy default:** prompt and response bodies are *not* logged. A time-boxed "verbose
  AI logging" toggle exists for debugging and auto-expires after 1 hour.

---

## 10. State restoration

Three independent layers, because they fail differently:

1. **Window/scene state** — `@SceneStorage` + macOS window restoration. Which screen, which
   selection, scroll position.
2. **Session state** — `session_checkpoint` rows written on every transition and on a 10 s
   heartbeat. Holds segment index, current item, elapsed/focus time, and the current draft
   answer.
3. **In-flight work** — `ai_job` rows. On launch, any job in `running` is reset to `queued`
   (jobs are designed idempotent), and the queue resumes.

Restoration is verified by the crash harness ([15-testing.md § 6](15-testing.md#6-crash--recovery-testing)),
not assumed.

---

## 11. Technology decisions at a glance

| Area | Choice | One-line rationale | ADR |
|---|---|---|---|
| UI | SwiftUI + targeted AppKit | Native feel, least code; AppKit only for text editor + custom table needs | [001](19-decision-log.md#adr-001-swiftui-first-with-appkit-escape-hatches) |
| Min OS | macOS 26.0 | Always-current single machine; forward-compat enforced by NFR-PLT-05…11 | [002](19-decision-log.md#adr-002-deployment-target-macos-260-with-forward-compatibility-as-a-requirement) |
| Persistence | GRDB / SQLite | FTS5, real migrations, raw SQL for analytics, WAL control, inspectable file | [003](19-decision-log.md#adr-003-grdb-over-swiftdata-and-core-data) |
| App pattern | MVVM + `@Observable` | 90% of TCA's benefit, zero dependency, no upgrade treadmill | [004](19-decision-log.md#adr-004-mvvm-and-observable-over-tca) |
| Modularity | Local SwiftPM packages | Compile-time enforcement of the dependency rule | [005](19-decision-log.md#adr-005-local-swiftpm-packages-for-modularity) |
| Embeddings | Core ML (bge-small class, 384-d) on ANE | Free, offline, private, ~2 ms/chunk on ANE | [006](19-decision-log.md#adr-006-on-device-core-ml-embeddings) |
| Local LLM | Ollama over HTTP | Keeps model memory out of the app's footprint | [007](19-decision-log.md#adr-007-out-of-process-local-inference-ollama) |
| Vector search | Accelerate brute-force over mmap'd fp16 | No C dependency; ~12 ms over 200k vectors | [008](19-decision-log.md#adr-008-brute-force-vector-search-before-an-index) |
| Analytics | Event journal + rebuildable projections | Retroactive metrics; cheap; auditable | [009](19-decision-log.md#adr-009-append-only-event-journal) |
| Undo | Soft delete + inverse-op journal | Survives relaunch, unlike `UndoManager` alone | [010](19-decision-log.md#adr-010-two-tier-undo) |
| Scheduling | FSRS | Materially better than SM-2, open reference implementation | [011](19-decision-log.md#adr-011-fsrs-over-sm-2) |
| Difficulty | Elo (items + learner) | Simple, robust at small n, upgradeable to IRT | [012](19-decision-log.md#adr-012-elo-for-adaptive-difficulty) |
| Sync | None — single Mac, encrypted portable backups | Multi-device SQLite sync is the highest-risk feature in the brief | [013](19-decision-log.md#adr-013-defer-multi-device-sync) |

**Total third-party runtime dependencies: 1** (GRDB). Core ML models are assets, not code
dependencies. Ollama is an external process, not linked. Markdown parsing uses Apple's
`swift-markdown` only if the built-in `AttributedString(markdown:)` proves insufficient for
code blocks and tables — decision deferred to M1, budgeted as dependency #2.

---

## 12. What this architecture deliberately does *not* do

Stated so these aren't re-litigated at every milestone:

- **No plugin system.** YAGNI for one user; adds an ABI surface to maintain forever.
- **No generic "AI agent" loop with open tool access.** Capabilities are a closed,
  hand-written set. This is a security posture as much as a design one — see
  [Security § 5](14-security.md#5-prompt-injection).
- **No CQRS/event-sourcing for domain state.** The event journal is for *analytics*.
  Domain tables are plain mutable state. Full event sourcing would triple the complexity for
  no benefit here.
- **No abstraction over SQLite.** Repositories return domain types, but they write SQL.
  Wrapping SQL in a generic query DSL is a well-known trap.
- **No microservice/XPC split.** One process. XPC would be added only if generated-code
  execution needs stronger isolation than a sandboxed subprocess provides.
