# Praxis — Personal AI Learning OS for macOS

> **Status: Phase 1 — Design. No code will be written until this documentation set is approved.**

Praxis is a single-user, local-first macOS application that acts as a lifelong learning
operating system: an AI tutor, coach, interviewer, and accountability partner that gets
measurably better at teaching *you* specifically, over years.

*"Praxis" is a working codename — rename before M0 if you prefer something else.*

---

## How to read this documentation

Read in this order. Documents 00–03 define **what** and **why**; 04–14 define **how**;
15–19 define **when**, **what could go wrong**, and **every decision that was made**.

| # | Document | Purpose |
|---|---|---|
| 00 | [Vision](docs/00-vision.md) | Why this exists, what success looks like, what it is *not* |
| 01 | [Product Requirements (PRD)](docs/01-prd.md) | Features, priorities, personas, non-goals, acceptance criteria |
| 02 | [Software Requirements (SRS)](docs/02-srs.md) | Numbered functional + non-functional requirements |
| 03 | [System Architecture](docs/03-architecture.md) | Layers, modules, dependency rules, process model, concurrency |
| 04 | [Data Model & Database Design](docs/04-data-model.md) | Full SQLite/GRDB schema, DDL, indexes, migration strategy |
| 05 | [Screen Designs & Wireframes](docs/05-screens-and-wireframes.md) | Every screen, wireframed, with state/empty/error variants |
| 06 | [User Flows](docs/06-user-flows.md) | End-to-end flows for every primary task |
| 07 | [Module & API Definitions](docs/07-module-api.md) | Every module's public Swift API + external provider contracts |
| 08 | [AI Architecture](docs/08-ai-architecture.md) | Capabilities, learner model, verification, pedagogy engine |
| 09 | [Prompt Architecture](docs/09-prompt-architecture.md) | Layered prompt composition, versioning, contracts, evaluation |
| 10 | [Model Routing Strategy](docs/10-model-routing.md) | Tiers, per-capability routing table, budgets, fallbacks |
| 11 | [Offline & Sync Architecture](docs/11-offline-and-sync.md) | Local-first design, job outbox, degradation ladder, multi-device |
| 12 | [File Handling & Knowledge Base](docs/12-file-handling.md) | Ingest pipeline, parsers, chunking, embedding, blob store |
| 13 | [Performance Strategy](docs/13-performance.md) | Budgets, techniques, measurement, known traps |
| 14 | [Security Strategy](docs/14-security.md) | Threat model, key handling, prompt injection, egress control, backups |
| 15 | [Testing Strategy](docs/15-testing.md) | Unit, integration, AI evaluation harness, crash/recovery, performance |
| 16 | [Roadmap & Milestones](docs/16-roadmap-and-milestones.md) | 11 milestones, each independently shippable |
| 17 | [Risks & Weaknesses](docs/17-risks-and-weaknesses.md) | Honest critique of this plan, with mitigations |
| 18 | [Future Enhancements](docs/18-future-enhancements.md) | Deliberately deferred, ranked by value/cost |
| 19 | [Decision Log (ADRs)](docs/19-decision-log.md) | Every significant design decision, with rejected alternatives |

---

## The 60-second summary

**Shape.** One native SwiftUI app. One SQLite database. One append-only event journal
that is the source of truth for all analytics. AI is a *service the app calls*, never a
thing the app depends on to function.

**Stack.** Swift 6 / SwiftUI / macOS 26 · GRDB (SQLite) · Core ML (embeddings on the
ANE) · Ollama (local LLM, out-of-process) · pluggable cloud LLM adapters. **One**
third-party runtime dependency (GRDB).

**Architecture.** MVVM + repository pattern over a pure-Swift domain core, split into
local SwiftPM packages with a one-way dependency rule. Not TCA — see
[ADR-004](docs/19-decision-log.md#adr-004-mvvm-and-observable-over-tca).

**Pedagogy.** FSRS for scheduling, Elo for adaptive difficulty, evidence-backed learner
traits instead of vibes-based "personality". Every number shown to you is decomposable
into its inputs. See [ADR-011](docs/19-decision-log.md#adr-011-fsrs-over-sm-2) and
[ADR-012](docs/19-decision-log.md#adr-012-elo-for-adaptive-difficulty).

**AI cost: $0.** Local (Ollama) and on-device (Core ML) first, free-tier cloud APIs second,
nothing paid ever. A `$0.00` ceiling is enforced at the transport layer, so a paid call is
structurally impossible rather than merely discouraged. Quotas, not dollars, are the
constraint — see [Model Routing](docs/10-model-routing.md).

**Honesty rule.** The app never asserts something about you it cannot show evidence for.
Every mastery score, every "you're burning out", every "study this next" is clickable
down to the raw attempts that produced it.

---

## Decisions made (11 Aug 2026)

Four questions gated M0. All four are answered; the documents reflect them. Rationale and
consequences in [17 § 6](docs/17-risks-and-weaknesses.md#6-decisions-made-11-august-2026).

| | Decision | Consequence |
|---|---|---|
| **Devices** | **One Mac only** | Multi-device sync deferred permanently. ~4 weeks saved and the riskiest subsystem avoided. Encrypted portable backups cover new-machine and disk-failure. Schema stays sync-ready ([ADR-013](docs/19-decision-log.md#adr-013-defer-multi-device-sync)) |
| **AI budget** | **Local or free models only — $0** | Routing is quota-driven, not cost-driven. T3 frontier tier is gone; concept-graph and roadmap quality drop and are compensated with editing and seed graphs. Free-tier training-data exposure is now an explicit privacy trade-off ([ADR-021](docs/19-decision-log.md#adr-021-zero-spend-local-and-free-tier-only)) |
| **First skill** | **DSA / programming** | Code editor + sandboxed runner move **into M4**, not post-v1. `executed` becomes the primary verification path. Codeforces import promoted. MVP grows to ~14 weeks ([16 § M4](docs/16-roadmap-and-milestones.md#m4--session-engine--code-4-weeks)) |
| **Min macOS** | **macOS 26.0**, must survive future OS releases | Newest APIs available with no availability checks. Forward-compatibility becomes a hard requirement with its own NFRs and an annual OS-beta test pass ([ADR-002](docs/19-decision-log.md#adr-002-deployment-target-macos-260-with-forward-compatibility-as-a-requirement)) |

---

## Repository layout (once approved)

```
learning-app/
├── README.md
├── docs/                       # this documentation set — kept current, not abandoned
├── Praxis.xcodeproj
├── App/                        # composition root, entitlements, assets
├── Packages/
│   ├── LearningCore/           # pure domain logic — zero I/O, zero UI
│   ├── Persistence/            # GRDB, migrations, repositories
│   ├── AIKit/                  # providers, router, job queue, prompts
│   ├── Retrieval/              # chunking, embedding, hybrid search
│   ├── Ingestion/              # file parsers, import pipeline
│   ├── Analytics/              # rollups, metric computation
│   ├── DesignSystem/           # tokens, primitives, charts
│   ├── Features/               # one target per feature area
│   └── TestSupport/            # fixtures, fakes, golden sets
├── Evals/                      # AI evaluation golden sets + runner
└── Tools/                      # scripts: schema dump, eval run, crash harness
```
