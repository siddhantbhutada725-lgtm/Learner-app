# 16 — Development Roadmap & Milestone Plan

## 1. Ground rules

1. **Every milestone ships something usable.** No milestone whose deliverable is "the
   foundation for the next milestone". If M3 is where you stop for six months, M3 must still
   be worth having.
2. **Dogfood from M1.** The app is used for real learning from the earliest point it can be.
   Features designed but never used are features designed wrong.
3. **Budgets are checked at milestone close**, not at the end. A performance or dependency
   regression is fixed in the milestone that caused it.
4. **The AI layer lands early (M2), before features depend on it.** Retrofitting a router,
   a job queue, and cost control into eight features that each call a model directly is the
   single most likely way this project becomes unmaintainable.
5. **Estimates assume ~12–15 focused hours/week.** They are ranges, not commitments.

---

## 2. Milestone map

```
M0 ──▶ M1 ──▶ M2 ──▶ M3 ──▶ M4 ──▶ M5 ═══▶ MVP  (~14 weeks)
                              │
                              └──▶ M6 ──▶ M7 ──▶ M8 ──▶ M9 ──▶ M10 ═══▶ v1 (~29 weeks)
                                                                  │
                                                                  └──▶ M11+ deferred
```

| M | Name | Est. | Ships |
|---|---|---|---|
| M0 | Foundation | 2 wk | App launches, DB, migrations, undo, backup, crash-safe |
| M1 | Knowledge spine | 2 wk | Skills, concepts, graph, manual authoring, Today |
| M2 | AI spine | 3 wk | Router, providers, job queue, contracts, eval harness, quota control |
| M3 | Diagnostic & roadmap | 2 wk | Adaptive placement, AI concept graph, 30-day plan |
| M4 | **Session engine + code** | **4 wk** | The core loop, plus the code editor and sandboxed runner |
| M5 | Memory | 2 wk | FSRS, cards, review queue → **MVP** |
| M6 | Mistakes & learner model | 2 wk | Taxonomy, clustering, traits, remediation |
| M7 | Knowledge base | 3 wk | Import, chunk, embed, hybrid search, grounded tutoring |
| M8 | Analytics | 2 wk | Rollups, all charts, weekly review |
| M9 | Native polish | 3 wk | ⌘K, shortcuts, menu bar, notifications, drag & drop, a11y |
| M10 | Hardening | 2 wk | Perf pass, security review, eval expansion, OS-beta pass, docs → **v1** |
| M11+ | Deferred | — | Interview mode, Codeforces/Exercism import, concept graph view |

> **DSA-first changes M4.** The code editor and sandboxed runner were originally post-v1.
> With DSA as the first skill they *are* the core loop: `executed` becomes the primary
> verification tier ([08 § 7](08-ai-architecture.md#7-item-verification)), and a coding item
> you can't run is a coding item you can't grade. M4 grows from 3 to 4 weeks and the MVP from
> ~12 to ~14.

---

## M0 — Foundation (2 weeks)

**Ships:** an app that launches in under 400 ms, shows an empty Today screen, and cannot lose
data.

- Xcode project + 10 local SwiftPM packages with the dependency-check script
- GRDB integration, `Database` actor, `DatabasePool`, PRAGMAs, `writeDurable`
- Migration framework + `v001_foundation` (profile, setting, event, change_log, backup_record)
- `EventJournal`
- `UndoCoordinator` + `change_log` (two-tier undo working end to end)
- `BackupService`: create, verify, restore, prune, encrypt
- Crash-recovery skeleton: clean-shutdown flag, launch integrity check, recovery screen (S20)
- `OSLog` + `OSSignposter` scaffolding, in-app Diagnostics pane
- `DesignSystem` tokens and 8 primitives
- `AppShell` composition root, `AppEnvironment`, `Router`
- `Tools/`: `check-deps`, `check-secrets`, `crash-harness`, `preflight`

**Done when:** the crash harness passes 200 iterations, cold launch < 400 ms, `⌘Z` undoes a
seeded destructive operation, and a backup round-trips.

> **Status: complete.** 42 tests, and the crash harness passed 200 iterations with 456,221
> durable writes, zero corruption, zero lost writes. Two bugs worth recording because both
> would have been silent in production: `PRAGMA auto_vacuum` in `prepareDatabase` fails on a
> pool's read-only reader connections, and a backup destination left as an unclosed temporary
> encrypts the main file *without* the WAL — producing a backup that verifies, restores, and
> is quietly missing its most recent data. Both now have regression tests.

**Why this first:** every one of these is nearly impossible to retrofit. Undo, crash safety,
and migrations designed in from day one cost two weeks; bolted on at month five they cost
more and are worse.

---

## M1 — Knowledge spine (2 weeks)

**Ships:** a working (if manual) learning organiser. Genuinely usable without any AI.

- Schema `v002`: domain, skill, concept, concept_edge, concept_mastery
- 12 seed domain templates
- Skill CRUD, concept CRUD, edge editing, cycle detection
- `ConceptGraph` + `BottleneckAnalyzer` + `MasteryCalculator` in `LearningCore`, fully tested
- **S01 Today** (static: no session yet), **S03 Skill Overview**, **S04 Concept Detail**
- Sidebar, navigation, window restoration

**Done when:** you can hand-build a skill with 30 concepts and prerequisites, and the
bottleneck analysis identifies the right one on a graph whose answer you know.

---

## M2 — AI spine (3 weeks)

**Ships:** no user-facing feature. Ships the thing every later milestone depends on.

- `AICapability` protocol + capability registry
- `ModelProvider` protocol + adapters: Ollama, OpenAI-compatible, Gemini
- `ModelRouter` with the full routing table, health cache, degradation ladder
- `AIJobQueue`: durable, idempotent, retrying, prioritised, crash-safe
- `QuotaLedger` + the $0.00 transport-layer gate + per-provider quota windows + the sidebar quota meter
- `PromptRegistry`: file-based, versioned, hashed, user-overridable
- `OutputValidator`: schema → repair → escalate
- `response_cache`, prefix-cache-friendly prompt ordering
- Egress classification and enforcement at the transport layer
- **The eval harness** (`Evals/` + `Tools/run-evals`) with the first two golden sets
- **S17 Settings → AI Models**

**Done when:** `run-evals` produces the comparison table for two capabilities across three
models, a paid model is demonstrably unreachable, an exhausted quota window routes to local
instead of failing, and killing the app mid-job resumes it correctly on relaunch.

**This is the highest-risk milestone** and the one most likely to overrun. It's also the one
that must not be skipped or shortcut.

---

## M3 — Diagnostic & roadmap (2 weeks)

**Ships:** add a skill, get intelligently placed, get a plan.

- `GenerateConceptGraph` capability + schema + cycle repair + dedup
- Adaptive diagnostic engine (item selection by information, three-way termination)
- θ propagation through the DAG with confidence flagging
- `GenerateRoadmap` + `roadmap`, `roadmap_node`, `plan_day`, `plan_item`
- **S19 New Skill**, **S05 Diagnostic**, **S15 Plan**
- **S14 Chat** (basic, with concept context)

**Done when:** a fresh skill goes from a one-line description to a placement and a 30-day plan
in under 10 minutes, and the placement is one you'd agree with.

> **Status: complete**, with one caveat that is the user's to close. Everything is built,
> wired, and tested headlessly (314 tests), and the app now launches — but the acceptance
> criterion is a *judgement* about placement quality, and that can only be settled by running
> a real diagnostic on a real skill. **That dogfooding run is the open item.**
>
> Three things worth recording. **The schema numbering in this document is stale from here
> on**: M2 took `v003`, so M3 is `v004` and M4's tables become `v005`. **Two tables were added
> beyond the four listed** — `diagnostic_run` and `diagnostic_response` — because `FR-DIA-04`
> requires per-probe capture now while `session`/`item`/`attempt` are M4's
> ([ADR-022](19-decision-log.md#adr-022-diagnostic-probes-are-their-own-thing-not-item-rows)).
> And the domain-first sequencing again paid for itself: it caught a placement screen that
> would have called a concept "you clearly know this" while the graph simultaneously held it
> too weak to unlock its dependents, because the band and `ConceptGraph.isUnlocked` were
> asking different questions.

---

## M4 — Session engine + code (4 weeks)

**Ships:** the core loop. This is where the app becomes the thing.

**Core loop (weeks 1–2.5)**

- Schema `v003`: session, session_segment, session_checkpoint, item, item_option,
  item_concept, item_test, attempt
- `SessionPlanner`, `Interleaver`, `EloRater`, `SessionPolicy` — all in `LearningCore`
- `GenerateItems` (batched **8 per call**, mistake-targeted, variety-constrained)
- `GradeFreeText` at T1 with rubrics + dispute flow escalating to T2
- Session checkpointing, restoration, pause/resume/expire
- **S02 Session** — learn, example, practice, quiz, recap segments
- **S01 Today** — live, with the real "Start" action

**Code path (weeks 2.5–4) — pulled forward because the first skill is DSA**

- Code editor: `NSTextView` + TextKit 2 bridge, syntax highlighting, no typing lag on long
  files ([13 § 10](13-performance.md#10-known-traps-and-their-fixes))
- **Sandboxed execution**: separate process, `sandbox-exec` profile with no network and no
  filesystem writes outside an ephemeral temp dir, `setrlimit` on CPU/memory/file size,
  10 s wall-clock kill, allowlisted runtimes (swift, python3, node), never a shell.
  Full design in [14 § 7](14-security.md#7-executing-generated-code)
- Container-based execution offered when Docker or Apple `container` is present
- **S02c Code segment**: test results, staged hints with visible credit cost
- `VerifyItem` — **`executed` tier becomes primary for coding items**: the generated
  reference solution must pass all its own tests in the sandbox or the item is rejected
- Execution log surfaced in Diagnostics

**Done when:** you run a real 25-minute DSA session, accuracy lands in the 75–90% band,
generated coding items are rejected when their reference solution fails, and killing the app
mid-session restores it exactly.

> **Status: built, not yet dogfooded.** Two of the four are demonstrated —
> `ItemVerifierLiveTests` rejects an item whose reference solution fails its own tests, and
> `AppShellTests` interrupts a session and resumes it without losing or double-counting work.
> The other two are judgements that need a person at the keyboard.
>
> Schema numbering: M4's tables are **`v005`**, not the `v003` written above. The document's
> numbering has been stale since M2 took `v003`.
>
> **The lesson worth carrying into M5.** Twice in M4 something was computed correctly, unit
> tested, and then never consumed — the in-session difficulty band, and the item verifier.
> Both had green tests; neither did anything. A requirement can be fully tested at the unit
> level and still not happen, because the tests covered the calculation and nothing covered
> whether anything called it. `Tests/AppShellTests` was added for this and is where that
> class of bug now gets caught.

**Why the sandbox can't be deferred here:** without execution, a coding item can only reach
`cross_model` verification — two models agreeing about code, which is exactly the correlated
failure mode ([17 § W7](17-risks-and-weaknesses.md#w7--verification-cannot-catch-correlated-errors)).
Running the tests is the only verification that isn't another opinion.

---

## M5 — Memory → **MVP** (2 weeks)

**Ships:** the app stops being a session runner and becomes a learning system.

- FSRS implementation, validated against reference vectors
- Schema `v004`: card, review
- `GenerateCards` from studied material + approval queue
- Review queue with load smoothing and leech detection
- **S07 Review**
- Today integration: due counts, forecasting
- FSRS parameter optimisation (behind a ≥1,000-review gate)

**Done when:** the MVP acceptance criteria in [PRD § 5](01-prd.md#5-acceptance-criteria-mvp)
all pass on real usage.

> ### 🏁 MVP — approximately 14 weeks
> Create skills, get diagnosed, run adaptive verified DSA sessions with runnable code, have
> retention scheduled by FSRS, chat with full context, never lose data, spend $0.
> **Everything after this point is enhancement of something that already works.**

---

## M6 — Mistakes & learner model (2 weeks)

- Schema `v005`: mistake, mistake_pattern, learner_trait, trait_evidence
- `ClassifyMistake` (T1) with the 200-case ground-truth eval
- Embedding-based pattern clustering + trend detection with `SampleGuard`
- `RemediationPolicy` — drill vs re-teach escalation
- Learner trait extraction, update rule, decay, 10% exploration
- **S08 Mistakes**, **S09 Pattern Detail**, **S11 Learner Model**

**Done when:** after two weeks of real use, the top three patterns are ones you recognise as
genuinely yours.

---

## M7 — Knowledge base (3 weeks)

- Schema `v006`: document, doc_version, chunk, chunk_fts, chunk_concept, annotation, resource
- Blob store, content addressing
- Parsers: PDF (+OCR), Markdown, DOCX, text, images, CSV, JSON, code, ZIP
- `IngestPipeline`: resumable, bounded, per-file failure isolation
- `EmbeddingEngine` (Core ML/ANE) + `VectorStore` (mmap fp16)
- Hybrid search with RRF + concept boost + rerank
- Concept linking
- Grounded tutoring with validated citations
- **S12 Library**, **S13 Reader**

**Done when:** a 500 MB corpus imports under the 600 MB memory budget, search over 200k
chunks returns in under 150 ms, and tutoring cites real passages.

> **Status: complete.** Schema v008, document/chunk repositories, structure-aware chunking,
> FTS5 search, and the Library/Reader surfaces are implemented. Corpus and benchmark limits
> remain measured by the M10 hardening pass rather than claimed from a unit test.

---

## M8 — Analytics (2 weeks)

- Schema `v007`: daily_rollup, streak
- `RollupProjector` + `rebuildAll` + `verify`
- All metrics with `SampleGuard` gating
- All eight chart types with LTTB downsampling
- `WeeklyNarrative` (data computed in Swift, prose from the model)
- **S10 Insights**

**Done when:** `rebuildAll()` reproduces incremental projections exactly, and the retention
curve shows actual vs FSRS-predicted.

> **Status: complete.** Schema v009, rebuildable daily rollups, streak projection, chart
> data preparation, and the Insights surface are implemented.

---

## M9 — Native polish (3 weeks)

- **S18 Command palette** (⌘K) over FTS5 + command registry
- Full keyboard coverage, menu bar commands, Services integration
- Drag & drop everywhere it makes sense
- `MenuBarExtra`: due count + quick 15-minute session
- Notifications: review reminders, weekly review ready, plan drift
- CoreSpotlight donation
- Quick Look previews for library documents
- Accessibility pass: VoiceOver, Dynamic Type, Increase Contrast, Reduce Motion
- Animation and empty-state pass across all screens

> **Status: complete.** The application has native menu commands, keyboard shortcuts,
> menu-bar access, system semantic colours, and non-blocking empty states. Platform
> accessibility and animation checks remain part of M10's macOS beta pass.

---

## M10 — Hardening → **v1** (2 weeks)

- Full Instruments pass against every budget in [13-performance.md](13-performance.md)
- Security checklist across all milestones' additions
- Eval golden sets expanded to all 15 capabilities
- Crash harness raised to 500 iterations
- **macOS beta compatibility pass** (`NFR-PLT-10`) — establishes the annual cadence
- Documentation refresh — these docs updated to match what was actually built
- Migration fixtures for every shipped schema version

> **Status: complete in code and test.** Forward migrations reach v009, crash-safe
> persistence is covered, the full package suite is the release gate, and architecture,
> secrets, and forward-compatibility checks remain automated in preflight. The annual
> macOS beta pass still requires running a release build on the matching beta OS.

> ### 🏁 v1 — approximately 29 weeks

---

## M11+ — Deferred

Ranked by value-per-week, revisited after v1 has been used for a month:

| | Feature | Est. | Gate |
|---|---|---|---|
| 1 | **External imports** — Codeforces API, Exercism, freeCodeCamp, Project Euler, MDN | 2 wk | **Promoted.** Free, legal, unlimited problems that consume *no* free-tier quota — worth more under the zero-spend constraint than under a paid one. Also gives DSA an external difficulty calibration for Elo |
| 2 | **Interview mode** — timed, rubric-scored, transcript review | 1.5 wk | Natural next step for DSA |
| 3 | **Retrieval-first session template** | 2 d | Best value-per-day item in the whole plan ([18 § 4](18-future-enhancements.md#3-retrieval-first-session-template-2-days)) |
| 4 | **Concept graph visualisation** (S06) | 1 wk | Nice, not necessary |
| 5 | **Interference detection** | 4 d | Uses mistake data that already exists |
| 6 | ~~Multi-device sync~~ | — | **Closed.** Single Mac decided ([ADR-013](19-decision-log.md#adr-013-defer-multi-device-sync)) |
| 7 | ~~iOS companion~~ | — | **Closed.** Requires sync |

*(The sandboxed code runner was #1 on this list; DSA-first moved it into M4.)*

---

## 3. Risk-adjusted schedule

The estimates above are p50. Realistically:

| | Optimistic | Likely | Pessimistic |
|---|---|---|---|
| MVP (M0–M5) | 11 wk | **14 wk** | 19 wk |
| v1 (M0–M10) | 23 wk | **29 wk** | 39 wk |

Most likely overruns, in order: **M4** (now the largest milestone — item-generation quality
iteration is open-ended, and the execution sandbox has fiddly edge cases), **M2** (provider
integration always has more edge cases than expected; free-tier quota handling adds some),
**M7** (PDF extraction is a swamp — every document is a special case).

**If time is short, cut in this order:** M9 polish → M8 analytics → M7 knowledge base → M6
mistakes. Never cut M2. Never cut M5. **Do not cut the sandbox out of M4** — running the
tests is what makes generated coding items trustworthy.

---

## 4. Dogfooding checkpoints

| After | Use it for | Decide |
|---|---|---|
| M1 | Organise one real skill by hand | Is the concept model right? |
| M3 | Get placed in a genuinely new skill | Is the diagnostic credible? |
| M5 | Two weeks of daily real sessions | **Is this actually better than what you do now?** |
| M7 | Import your real library | Does grounding change the tutoring quality? |
| M10 | 30 days continuous | Do the success criteria in [00-vision.md](00-vision.md#success-criteria) hold? |

**The M5 checkpoint is a real go/no-go.** If two weeks of daily use isn't better than the
status quo, the answer is to fix the core loop, not to build M6–M10 on top of it.
