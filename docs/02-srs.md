# 02 — Software Requirements Specification

Requirement IDs are stable and referenced by tests. Format: `FR-<area>-<n>` for functional,
`NFR-<area>-<n>` for non-functional. Each requirement states a **verification method**:
`T` = automated test, `E` = AI evaluation harness, `I` = instrumented measurement,
`M` = manual acceptance.

---

## 1. Scope & context

Praxis is a self-contained macOS application. It has no server component. It communicates
with: (a) the local filesystem, (b) `localhost` inference servers (Ollama / LM Studio),
(c) HTTPS endpoints of user-configured AI providers, (d) optional read-only HTTPS calls to
open content APIs. Nothing else.

**Actors:** the single user; local inference daemon; remote model providers; macOS system
services (Keychain, Notifications, Spotlight, File Coordination).

---

## 2. Functional requirements

### 2.1 Domains, skills, concepts (`FR-KNW`)

| ID | Requirement | Verify |
|---|---|---|
| FR-KNW-01 | The system shall allow creating, renaming, archiving and deleting domains. Deletion is soft and undoable. | T |
| FR-KNW-02 | The system shall ship with ≥ 12 seed domain templates (DSA, Programming, AI/ML, Web, DevOps, Mathematics, Electronics, Languages, Interview Prep, Certifications, System Design, Custom). | T |
| FR-KNW-03 | The system shall allow creating an arbitrary custom skill from a free-text description with no template. | M |
| FR-KNW-04 | The system shall generate a concept DAG for a skill, where each node has a name, a one-line definition, an estimated difficulty band, and typed edges (`prerequisite`, `related`, `refines`). | E |
| FR-KNW-05 | The generated DAG shall be acyclic. The system shall detect and break cycles before persisting, reporting which edges were removed. | T |
| FR-KNW-06 | The user shall be able to add, edit, merge, split, and delete concepts and edges manually; manual edits shall be marked `origin=user` and shall never be overwritten by regeneration. | T |
| FR-KNW-07 | The system shall support re-generating a DAG while preserving all user edits, all mastery data, and all attempt history for surviving concepts. | T |
| FR-KNW-08 | The user shall be able to mark a concept as `known` or `not_relevant`, which excludes it from scheduling while preserving it in the graph. | T |

### 2.2 Diagnostic & placement (`FR-DIA`)

| ID | Requirement | Verify |
|---|---|---|
| FR-DIA-01 | On skill creation the system shall run an adaptive diagnostic rather than asking the user to self-declare a level. | M |
| FR-DIA-02 | The diagnostic shall select each next item based on the current ability estimate, targeting maximum information (items near current θ). | T |
| FR-DIA-03 | The diagnostic shall terminate when the standard error of θ falls below a threshold, or after a hard cap of 25 items / 12 minutes, whichever comes first. | T |
| FR-DIA-04 | The diagnostic shall capture, per item: correctness, response latency, and self-reported pre-answer confidence (1 keystroke, skippable). | T |
| FR-DIA-05 | The diagnostic shall produce initial θ estimates for concepts it directly probed, and propagated estimates for unprobed concepts via the prerequisite DAG, flagged with lower confidence. | T |
| FR-DIA-06 | The system shall present the placement result with its reasoning and allow the user to override any concept's placement. | M |
| FR-DIA-07 | The system shall offer re-diagnosis when a skill has been idle ≥ 45 days. | T |

### 2.3 Sessions (`FR-SES`)

| ID | Requirement | Verify |
|---|---|---|
| FR-SES-01 | A session shall consist of ordered segments drawn from: `learn`, `example`, `practice`, `quiz`, `code`, `flashcard`, `recap`. | T |
| FR-SES-02 | The system shall support session types: `study`, `review`, `drill`, `interview`, `diagnostic`, `freeform`. | T |
| FR-SES-03 | Session state shall be checkpointed to durable storage on every state transition and at least every 10 seconds during activity. | T |
| FR-SES-04 | After abnormal termination (crash, force quit, power loss), relaunch shall restore the in-progress session to within one user action of its prior state. | T |
| FR-SES-05 | The system shall track focused time separately from elapsed time, pausing focus accounting when the app loses key-window status for > 30 seconds. | T |
| FR-SES-06 | The system shall adapt difficulty within a session: after 3 consecutive correct answers at the current band, raise; after 2 consecutive incorrect, lower. | T |
| FR-SES-07 | The system shall interleave concepts within a `practice` segment rather than blocking, when ≥ 3 concepts are in scope. | T |
| FR-SES-08 | Every session shall end with a recap listing: concepts touched, accuracy, mistakes made, cards created, and one next action. | M |
| FR-SES-09 | Sessions shall be pausable and resumable across app launches for up to 24 hours, after which they auto-close with partial credit. | T |

### 2.4 Items & assessment (`FR-ITM`)

| ID | Requirement | Verify |
|---|---|---|
| FR-ITM-01 | The system shall support item types: `mcq`, `multi_select`, `short_answer`, `long_answer`, `coding`, `debugging`, `system_design`, `practical_task`, `interview`. | T |
| FR-ITM-02 | Each item shall carry difficulty band ∈ {easy, medium, hard, expert} and a numeric Elo rating. | T |
| FR-ITM-03 | Each item shall record provenance: `ai_generated` (with model + prompt version), `imported` (with source + licence), or `user_authored`. | T |
| FR-ITM-04 | Each item shall carry a verification status ∈ {`unverified`, `self_consistent`, `cross_model`, `executed`, `user_confirmed`, `rejected`}. | T |
| FR-ITM-05 | Only items with status ≥ `cross_model` shall contribute to mastery estimates. `unverified` items may be practised, clearly badged. | T |
| FR-ITM-06 | Coding items shall be generated with a reference solution and ≥ 3 test cases; verification requires the reference solution to pass all tests in a sandboxed run. | T |
| FR-ITM-07 | Free-text answers shall be graded against a rubric, producing a 0–1 score plus itemised rubric feedback, not a bare verdict. | E |
| FR-ITM-08 | The user shall be able to dispute any grade in one action; disputes shall be logged and shall re-grade with a higher tier model. | T |
| FR-ITM-09 | The system shall never present the same item twice within 14 days unless it is a scheduled review. | T |
| FR-ITM-10 | Item generation shall be idempotent per (concept, difficulty, seed) so that regeneration during retry does not duplicate content. | T |

### 2.5 Spaced repetition (`FR-SRS`)

| ID | Requirement | Verify |
|---|---|---|
| FR-SRS-01 | The system shall implement FSRS (v5 or later) for scheduling, with per-card stability, difficulty, and state. | T |
| FR-SRS-02 | The scheduler shall reproduce the published FSRS reference test vectors exactly. | T |
| FR-SRS-03 | The system shall support ratings: `again`, `hard`, `good`, `easy`. | T |
| FR-SRS-04 | Daily review load shall be capped at a user-configurable maximum; overdue backlog shall be spread forward rather than presented in full. | T |
| FR-SRS-05 | Cards failed ≥ 8 times ("leeches") shall be suspended from drilling and routed to a re-teaching session instead. | T |
| FR-SRS-06 | The system shall generate cards automatically from studied material, subject to user review before they enter the schedule. | M |
| FR-SRS-07 | Every review shall be logged immutably with the full pre-review card state, enabling later parameter optimisation and full reconstruction. | T |
| FR-SRS-08 | The system shall optionally optimise FSRS parameters from the personal review log once ≥ 1,000 reviews exist. | T |

### 2.6 Mistakes (`FR-MIS`)

| ID | Requirement | Verify |
|---|---|---|
| FR-MIS-01 | Every incorrect or partially correct attempt shall create a `mistake` row. | T |
| FR-MIS-02 | Mistakes shall be classified into a fixed top-level taxonomy: `conceptual`, `procedural`, `careless`, `recall`, `time_management`, `misread`, `overconfidence`. | E |
| FR-MIS-03 | Each mistake shall record a free-text subtype, the concept(s) implicated, and a short explanation of *why* it likely happened. | E |
| FR-MIS-04 | The system shall cluster mistakes into recurring patterns using embedding similarity plus taxonomy agreement. | T |
| FR-MIS-05 | Each pattern shall display occurrence count, first/last occurrence, and trend (improving / flat / worsening) with the sample size shown. | T |
| FR-MIS-06 | Trends shall not be displayed for patterns with fewer than 5 occurrences; the UI shall say "not enough data" instead. | T |
| FR-MIS-07 | The user shall be able to launch a targeted drill session for any pattern. | M |
| FR-MIS-08 | The user shall be able to reclassify or dismiss any mistake; user reclassification takes precedence permanently. | T |

### 2.7 Learner model (`FR-LMD`)

| ID | Requirement | Verify |
|---|---|---|
| FR-LMD-01 | The system shall maintain structured learner traits, each with: key, value, confidence, evidence count, source, and last-updated timestamp. | T |
| FR-LMD-02 | No trait shall exist without at least one linked piece of evidence (an event, attempt, or explicit user statement). | T |
| FR-LMD-03 | The user shall be able to view every trait, see its evidence, edit its value, pin it, or delete it. | M |
| FR-LMD-04 | Trait confidence shall decay over time absent reinforcing evidence (half-life configurable, default 120 days). | T |
| FR-LMD-05 | Only traits above a confidence threshold shall be injected into prompts, subject to a token budget. | T |
| FR-LMD-06 | The system shall never surface an inference about the user's emotional state as a statement of fact; such inferences shall be phrased as questions. | M |

### 2.8 AI orchestration (`FR-AIO`)

| ID | Requirement | Verify |
|---|---|---|
| FR-AIO-01 | All AI work shall be expressed as named capabilities with typed inputs and schema-validated outputs. | T |
| FR-AIO-02 | The router shall select a provider/model per capability based on: required capability tier, network availability, data classification, latency budget, and remaining cost budget. | T |
| FR-AIO-03 | The system shall support providers: Ollama, LM Studio (OpenAI-compatible), Google Gemini, OpenAI-compatible HTTP (DeepSeek, Groq, OpenRouter, Mistral, Together), and Anthropic. | T |
| FR-AIO-04 | Adding a new provider shall require implementing one protocol and adding one routing entry — no changes to feature code. | T |
| FR-AIO-05 | All non-interactive AI work shall run through a durable job queue that survives app restart. | T |
| FR-AIO-06 | Jobs shall be retried with exponential backoff and jitter, with a per-job maximum attempt count and a dead-letter state. | T |
| FR-AIO-07 | Every AI call shall be logged with: capability, provider, model, prompt version, token counts, cost, latency, cache status, and outcome. | T |
| FR-AIO-08 | **The system shall enforce a hard spend ceiling of $0.00 at the transport layer.** Any model with a non-zero configured cost shall be unreachable by construction, not merely deprioritised. | T |
| FR-AIO-08a | The system shall track free-tier quota per provider across sliding request-per-minute, request-per-day, and token-per-day windows, persisted across launches. | T |
| FR-AIO-08b | On quota exhaustion the system shall route to the next available free provider, then to local models, then defer — with a visible, non-modal indication and the window's reset time. | T |
| FR-AIO-08c | An HTTP 429 shall be treated as a routing signal, marking that provider's window exhausted until its reset time, not as a retryable error. | T |
| FR-AIO-08d | Each provider shall record whether it trains on submitted data; this shall be displayed in Settings and on every row of the egress log. | T |
| FR-AIO-08e | A local-only mode shall be available globally and per skill, routing all work to T0/T1 with no cloud egress whatsoever. | T |
| FR-AIO-09 | Structured outputs shall be validated against a JSON schema; on failure the system shall attempt one repair pass before escalating tier. | T |
| FR-AIO-10 | Responses shall be cached by (capability, model, prompt hash) with a per-capability TTL. | T |
| FR-AIO-11 | Streaming shall be used for all user-facing generative output. | M |
| FR-AIO-12 | Any AI request shall be cancellable by the user, and cancellation shall stop token consumption. | T |

### 2.9 Knowledge base (`FR-KBS`)

| ID | Requirement | Verify |
|---|---|---|
| FR-KBS-01 | The system shall import: PDF, Markdown, DOCX, TXT, RTF, PNG/JPEG/HEIC, CSV, JSON, source code files, and ZIP archives. | T |
| FR-KBS-02 | Import shall be non-blocking, resumable, and shall report per-file progress and per-file failure without aborting the batch. | T |
| FR-KBS-03 | Scanned PDFs and images shall be OCR'd on device using Vision. | T |
| FR-KBS-04 | Files shall be stored content-addressed by SHA-256, deduplicated automatically. | T |
| FR-KBS-05 | Extracted text shall be chunked structure-aware (respecting headings, code blocks, list boundaries) with configurable size and overlap. | T |
| FR-KBS-06 | Chunks shall be embedded on-device via Core ML and indexed for both vector and full-text (FTS5) search. | T |
| FR-KBS-07 | Search shall be hybrid: reciprocal-rank fusion of BM25 and cosine similarity, with optional rerank. | T |
| FR-KBS-08 | Chunks shall be linkable to concepts, automatically (AI-tagged) and manually. | T |
| FR-KBS-09 | Tutoring answers shall cite source chunks with document name and location when KB content is used. | M |
| FR-KBS-10 | ZIP extraction shall enforce limits on entry count, compression ratio, path depth, total uncompressed size, and shall reject path traversal entries. | T |
| FR-KBS-11 | Documents shall be markable **Private**, which excludes their content from all non-local model calls. | T |
| FR-KBS-12 | Export shall reproduce original files byte-identically. | T |

### 2.10 Analytics (`FR-ANL`)

| ID | Requirement | Verify |
|---|---|---|
| FR-ANL-01 | All analytics shall derive from the append-only `event` journal; rollup tables shall be fully rebuildable from it. | T |
| FR-ANL-02 | The system shall provide daily, weekly, monthly, and yearly views. | M |
| FR-ANL-03 | Chart types: activity heatmap, session timeline, concept radar, mastery map, streak graph, retention curve, review forecast, accuracy-vs-difficulty. | M |
| FR-ANL-04 | Metrics: study time, focus time, items attempted, accuracy, learning velocity, retention rate, consistency, concepts mastered, review adherence, cost. | T |
| FR-ANL-05 | Every metric shall expose a plain-English definition and its computation window in place. | M |
| FR-ANL-06 | Metrics computed over fewer than the configured minimum sample shall be suppressed with an explicit "insufficient data" state rather than displayed. | T |
| FR-ANL-07 | No chart shall render more than 2,000 points; larger series shall be downsampled (LTTB) before reaching the view. | I |
| FR-ANL-08 | A weekly review shall be generated summarising the week strictly from recorded data, with ≤ 3 concrete next actions. | E |

### 2.11 Data safety (`FR-DAT`)

| ID | Requirement | Verify |
|---|---|---|
| FR-DAT-01 | Every destructive action shall be undoable; undo shall be available via ⌘Z and from a visible history. | T |
| FR-DAT-02 | Deletion shall be soft (tombstoned) with a configurable purge delay (default 30 days). | T |
| FR-DAT-03 | Redo shall be supported for all undoable actions until a new action supersedes the stack. | T |
| FR-DAT-04 | The system shall create automatic local backups: hourly (keep 24), daily (keep 30), weekly (keep 12). | T |
| FR-DAT-05 | Backups shall be verified after creation by opening the copy and running an integrity check. | T |
| FR-DAT-06 | Backups shall be encrypted at rest with a key held in the Keychain. | T |
| FR-DAT-07 | The system shall support full export to a documented, open format (SQLite file + JSON manifest + original blobs). | T |
| FR-DAT-08 | Restore shall be atomic: either the restored database is fully in place or the prior one is untouched. | T |
| FR-DAT-09 | The system shall detect database corruption on launch and offer restore from the newest verified backup. | T |

### 2.12 Offline (`FR-OFF`)

| ID | Requirement | Verify |
|---|---|---|
| FR-OFF-01 | All reading, reviewing, practising of existing items, analytics, search, and note-taking shall function with no network. | T |
| FR-OFF-02 | The system shall pre-provision items for the next 3 planned days when online, idle, and on AC power. | T |
| FR-OFF-03 | Capabilities requiring cloud models shall degrade per the documented ladder, never fail silently. | T |
| FR-OFF-04 | Queued AI jobs shall execute automatically on connectivity restoration, in priority order. | T |
| FR-OFF-05 | Network state changes shall be reflected in the UI within 2 seconds. | I |
| FR-OFF-06 | If a local inference server is available, offline mode shall use it transparently. | T |

---

## 3. Non-functional requirements

### 3.1 Performance (`NFR-PRF`)

| ID | Requirement | Target | Verify |
|---|---|---|---|
| NFR-PRF-01 | Cold launch to interactive Today screen | ≤ 400 ms p95 | I |
| NFR-PRF-02 | Warm launch | ≤ 150 ms p95 | I |
| NFR-PRF-03 | Idle resident memory | ≤ 180 MB | I |
| NFR-PRF-04 | Peak memory during a session | ≤ 350 MB | I |
| NFR-PRF-05 | Peak memory during KB import of a 500 MB corpus | ≤ 600 MB | I |
| NFR-PRF-06 | Main thread never blocked | no block > 8 ms | I |
| NFR-PRF-07 | Scroll and animation | 120 fps on ProMotion, no dropped frames on lists ≤ 10k rows | I |
| NFR-PRF-08 | DB read query p95 | ≤ 10 ms | I |
| NFR-PRF-09 | Hybrid search over 200k chunks p95 | ≤ 150 ms | I |
| NFR-PRF-10 | Time to first token, local model | ≤ 800 ms | I |
| NFR-PRF-11 | Idle CPU (app foreground, no activity) | < 0.5% | I |
| NFR-PRF-12 | Disk footprint excluding user blobs and models | ≤ 250 MB after 1 year | I |
| NFR-PRF-13 | No timers or polling while idle; all wakeups event-driven | 0 idle wakeups/sec | I |

### 3.2 Reliability (`NFR-REL`)

| ID | Requirement | Verify |
|---|---|---|
| NFR-REL-01 | `kill -9` at any point shall not corrupt the database; verified by a 200-iteration randomized harness. | T |
| NFR-REL-02 | Unsaved user text (answers, notes) shall be recoverable after abnormal termination, losing at most 5 seconds. | T |
| NFR-REL-03 | The app shall survive system sleep/wake, network interface changes, and display reconfiguration without state loss. | M |
| NFR-REL-04 | No user action shall be lost due to an AI provider failure; the work shall queue or degrade. | T |
| NFR-REL-05 | Schema migrations shall be forward-only, transactional, and tested against a fixture database of every prior version. | T |
| NFR-REL-06 | Unhandled errors shall be logged with context and surfaced non-modally; the app shall not crash on recoverable errors. | T |

### 3.3 Security & privacy (`NFR-SEC`)

| ID | Requirement | Verify |
|---|---|---|
| NFR-SEC-01 | API keys shall be stored only in the Keychain with `WhenUnlockedThisDeviceOnly`, never in files, defaults, or logs. | T |
| NFR-SEC-02 | The app shall run sandboxed with the Hardened Runtime and the minimum entitlement set. | T |
| NFR-SEC-03 | Content from ingested documents shall never be able to trigger tool invocation or alter system instructions. | T, E |
| NFR-SEC-04 | Data classified Private shall never be transmitted to a non-local endpoint; enforced at the transport layer, not by convention. | T |
| NFR-SEC-05 | An auditable egress log shall record every outbound request: endpoint, capability, byte count, and what data classes were included. | T |
| NFR-SEC-06 | Backups shall be encrypted with ChaCha20-Poly1305; the key shall never be written to disk unencrypted. | T |
| NFR-SEC-07 | Generated code shall not execute without an explicit sandbox and a user-visible indication that execution occurred. | T |
| NFR-SEC-08 | Logs shall redact prompt/response bodies by default; verbose logging shall be opt-in and time-limited. | T |

### 3.4 Maintainability (`NFR-MNT`)

| ID | Requirement | Verify |
|---|---|---|
| NFR-MNT-01 | Third-party runtime dependencies ≤ 4, each justified in the decision log. | T |
| NFR-MNT-02 | The domain core (`LearningCore`) shall have zero imports outside the standard library and `Foundation`. | T |
| NFR-MNT-03 | Feature modules shall not import one another; cross-feature communication goes through the app shell. | T |
| NFR-MNT-04 | `LearningCore` line coverage ≥ 90%; `Persistence` ≥ 80%. | T |
| NFR-MNT-05 | Swift 6 language mode with strict concurrency; no `@unchecked Sendable` without a written justification comment. | T |
| NFR-MNT-06 | Every public type and function in package targets shall carry a doc comment. | T |
| NFR-MNT-07 | Prompts shall live in versioned files, not string literals in code. | T |

### 3.5 Usability (`NFR-USA`)

| ID | Requirement | Verify |
|---|---|---|
| NFR-USA-01 | Every primary action reachable by keyboard; a command palette (⌘K) exposes all commands. | M |
| NFR-USA-02 | Full VoiceOver labelling and Dynamic Type support; charts have text alternatives. | M |
| NFR-USA-03 | Full support for light/dark appearance, Increase Contrast, and Reduce Motion. | M |
| NFR-USA-04 | No modal blocking dialogs during a session. | M |
| NFR-USA-05 | Every long-running operation shows determinate progress and is cancellable. | M |
| NFR-USA-06 | Colour is never the sole carrier of information. | M |

### 3.6 Platform (`NFR-PLT`)

| ID | Requirement | Verify |
|---|---|---|
| NFR-PLT-01 | Deployment target macOS 26.0; built with Xcode 26.x; Apple Silicon native (arm64), universal build not required. | T |
| NFR-PLT-02 | Standard macOS conventions: window restoration, Services, drag & drop, Quick Look previews, share sheet. | M |
| NFR-PLT-03 | Core ML inference shall prefer the Neural Engine, falling back to GPU then CPU. | I |
| NFR-PLT-04 | The app shall respect Low Power Mode by deferring background provisioning. | T |
| NFR-PLT-05 | **The app shall use no private, undocumented, or dynamically-resolved system API.** No `NSClassFromString` against system classes, no selector probing, no traversal of system view hierarchies. | T |
| NFR-PLT-06 | **No behaviour shall be gated on an OS version number** except through `#available`. Parsing `operatingSystemVersion` to branch logic is prohibited. | T |
| NFR-PLT-07 | **No layout shall depend on undocumented system metrics** — toolbar heights, sidebar widths, material thicknesses, or default control insets. Layout shall be computed from system spacing APIs. | M |
| NFR-PLT-08 | **All `switch` statements over system-provided enums shall handle `@unknown default`** without crashing or silently misbehaving. | T |
| NFR-PLT-09 | **No deprecated API shall remain at milestone close.** A deprecation warning is treated as a defect in the milestone that introduced it. Build treats deprecation warnings as errors in release configuration. | T |
| NFR-PLT-10 | **An annual macOS beta compatibility pass shall be performed** before each major OS release: full preflight suite plus the six UI flows on the first public beta, with findings fixed before the OS ships. | M |
| NFR-PLT-11 | Colours, materials, and typography shall use semantic system values only; no hardcoded values that imitate a system appearance. | T |

---

## 4. Constraints & assumptions

**Constraints**

- C1: Solo developer, part-time. Scope must be milestone-shippable.
- C2: No server. Every capability must work from a single Mac.
- C3: **AI spend is $0.** Local and free-tier models only; quota, not money, is the scarce
  resource ([ADR-021](19-decision-log.md#adr-021-zero-spend-local-and-free-tier-only)).
- C4: Local model quality is bounded by what runs in ~16 GB unified memory alongside the app.
- C5: Single Mac. No multi-device convergence
  ([ADR-013](19-decision-log.md#adr-013-defer-multi-device-sync)).
- C6: macOS 26.0 minimum, and the app must survive future macOS releases without a rebuild
  (`NFR-PLT-05…11`).

**Assumptions** (each is a risk if wrong — tracked in [17](17-risks-and-weaknesses.md))

- A1: Ollama or LM Studio is installed with an 8B-class model. Under C3 the local tier is
  load-bearing, not a fallback — the app works without it, but noticeably worse.
- A2: At least two free-tier cloud providers are configured, for quota headroom. With none,
  item generation drops to local quality and the app becomes a well-organised SRS.
- A3: FileVault is enabled. The security model leans on it for at-rest encryption.
- A4: The user reviews AI-generated content rather than trusting it blindly. The UI is
  designed to make review cheap, but it depends on the habit.
- A5: **Free-tier providers may train on submitted data.** The design assumes this is true by
  default and treats anything routed to them as public
  ([10 § 8](10-model-routing.md#8-the-privacy-cost-of-free-tiers)).
