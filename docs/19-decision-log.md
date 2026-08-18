# 19 — Decision Log (ADRs)

Every significant design decision, why it was made, what was rejected, and what would change
it. **This is the document to keep current** — decisions change less often than code, and a
decision without a recorded rationale gets re-litigated every few months.

Format: Context → Decision → Alternatives rejected → Consequences → Reversal cost.

---

## ADR-001: SwiftUI first, with AppKit escape hatches

**Context.** Native macOS app, solo developer, first-party feel required, some genuinely hard
UI (code editor, node graph, 365-cell heatmap, long markdown documents).

**Decision.** SwiftUI for everything. Drop to AppKit via `NSViewRepresentable` in exactly
three places: the **code editor** (`NSTextView` + TextKit 2), the **concept graph**
(`Canvas`, which is SwiftUI but draw-based), and **PDF viewing** (`PDFView`).

**Rejected.**
- *All AppKit* — 3–4× the code for the 90% of screens that are lists and forms. Modern macOS
  design language is easier to reach in SwiftUI.
- *All SwiftUI, no exceptions* — `TextEditor` cannot do syntax highlighting or handle long
  documents without typing lag. Fighting it costs more than the bridge.
- *Catalyst / cross-platform* — would not feel native, which is a stated requirement.

**Consequences.** Fastest path to a good-looking app. Three bridge components to maintain.
Occasional SwiftUI performance cliffs, mitigated by the techniques in
[13 § 5](13-performance.md#5-swiftui).

**Reversal cost.** Low per-screen. Any screen can be rewritten in AppKit independently.

---

## ADR-002: Deployment target macOS 26.0, with forward compatibility as a requirement

**Context.** Development machine runs macOS 26.6 with Xcode 26.6. Single user, single
machine, always kept current. The app must keep working when macOS 27, 28, 29 ship —
including on the day of the upgrade, without a rebuild.

**Decision.** Deployment target **macOS 26.0**. No backward-compatibility work. In exchange,
**forward compatibility is a first-class, tested requirement** (`NFR-PLT-05…09`), not an
assumption.

**Rejected.** *macOS 15.0* — would buy the ability to run one OS version behind, which this
single always-current machine will never need. It costs `#available` noise and forgoes the
newest APIs for a benefit that isn't real here.

**What forward compatibility actually requires** — this is the substance of the decision:

| Rule | Why |
|---|---|
| **No private or undocumented API.** Ever. No `NSClassFromString`, no selector probing, no reaching into view hierarchies | The single largest cause of apps breaking on a new macOS |
| **No OS-version branching except `#available`.** Never parse `operatingSystemVersion` to gate behaviour | Version-string logic breaks on the *next* version by construction |
| **No dependence on undocumented layout metrics** — toolbar heights, sidebar widths, material thicknesses, default control insets | Apple retunes these every release. Use system spacing and let layout compute |
| **Semantic colours and materials only.** Never hardcode a hex that mimics a system colour | Appearance changes across releases; semantic colours follow |
| **No deprecated API at milestone close.** A deprecation warning is a bug, fixed in the milestone that introduced it | Deprecated → removed is the standard arc |
| **Feature-detect, don't version-detect.** Check that a capability exists, not which OS is running | Survives features moving between releases |
| **Minimal entitlements, re-verified annually.** Each release tightens sandbox and TCC | New OS versions revoke what was previously tolerated |
| **No assumptions about bundled system libraries.** SQLite is linked via GRDB; don't depend on the system SQLite version | System library versions change silently |
| **Graceful unknown-state handling.** Any system API returning an enum handles `@unknown default` explicitly rather than crashing | New cases are added to system enums routinely |

**Testing.** An **annual OS-beta pass** is a scheduled task, not a reaction: install the
first macOS beta in a VM or on a spare volume, run the full preflight suite
([15 § 11](15-testing.md#12-ci)) plus the six UI flows, and fix findings before the public
release ships. Roughly a day of work each September.

**Consequences.** Cleanest possible code today. Every macOS 26 API available with no
`#available` checks. Cost: the forward-compat rules above are real constraints on how UI code
is written, and one scheduled day per year. Both are cheaper than the alternative, which is
discovering breakage the morning after an OS upgrade.

**Reversal cost.** Trivial to lower the target later — it only ever *adds* `#available`
checks.

---

## ADR-003: GRDB over SwiftData and Core Data

**Context.** Need: full-text search, complex analytical aggregation, deterministic
migrations, explicit WAL and durability control, vector-adjacent storage, an inspectable
file, and a five-year data horizon.

**Decision.** **GRDB.swift** over SQLite. The single significant third-party dependency.

**Rejected.**
- *SwiftData* — no FTS5, limited predicate expressiveness, opaque migrations, no control over
  durability semantics, and known performance cliffs on large datasets. Its advantage
  (SwiftUI integration) is small next to those costs for this workload.
- *Core Data* — capable, but `NSFetchRequest` for the analytics in
  [04 § 7](04-data-model.md#7-derived-value-definitions) is far more code than SQL, and its
  migration story is worse than GRDB's for complex changes.
- *Raw SQLite3 C API* — GRDB's value is precisely the safe, Swift-typed, `Sendable`-correct
  wrapper around exactly this. Writing it ourselves is a month for a worse result.
- *Realm* — proprietary format, acquisition risk, and fails the "inspectable with `sqlite3`"
  requirement.

**Consequences.** Full SQL. FTS5 for free. Migrations that are testable against fixture
databases. `ValueObservation` for reactive UI. One dependency, actively maintained, MIT, and
—critically— it produces an **ordinary SQLite file**. Even if GRDB disappeared tomorrow, the
data is fine.

**Reversal cost.** Medium — the `Persistence` package is the only affected code, and the
underlying file format is standard.

---

## ADR-004: MVVM and Observable over TCA

**Context.** The brief suggests MVVM *or* The Composable Architecture. Solo developer,
long-lived project, minimal dependencies, minimal memory.

**Decision.** **MVVM with `@Observable`**, a repository layer, protocol-based DI, and pure
domain logic in `LearningCore`.

**Rejected.**
- *TCA* — genuinely excellent for large teams and complex shared state. Costs here: a major
  dependency with a fast-moving API (breaking changes across versions are routine), a real
  learning and boilerplate tax, measurable runtime overhead from state diffing, and — most
  importantly — **it solves a problem this app doesn't have.** TCA's value is coordinating
  complex state across many features with many contributors. This app has one contributor and
  a mostly-independent set of screens over a shared database.
- *MVC* — poor fit for SwiftUI.
- *VIPER / Clean everywhere* — ceremony without benefit at this size.

**Consequences.** Less boilerplate, zero dependency, no upgrade treadmill, better performance.
The trade: less enforced structure, so discipline comes from the package boundaries
([03 § 3](03-architecture.md#3-package-graph)) instead of from a framework. That's why the
dependency rule is enforced by a build script rather than by convention.

**What would change this:** a second developer joining, or shared mutable state across
features becoming genuinely complex. Neither is currently true.

**Reversal cost.** High. This is a foundational choice.

---

## ADR-005: Local SwiftPM packages for modularity

**Context.** "Modular, feature-based, maintainable" is a stated requirement, and the largest
long-term risk to a solo project is a codebase that becomes a ball of mud.

**Decision.** A one-way dependency graph across ten local SwiftPM **targets**, enforced by
`Tools/check-deps.swift`.

**Refined during M0:** one package (`Packages/PraxisKit`) with ten targets, rather than ten
separate packages. Target-level dependencies give byte-for-byte the same compile-time
enforcement — a target cannot import what it does not declare — with one manifest instead of
ten, faster resolution, and a single local-package reference from the Xcode project. The
architecture is unchanged; only the packaging is.

**Rejected.**
- *One target with folders* — no enforcement. The `Feature_A → Feature_B` edge appears in
  month three and is never removed.
- *Separate repos* — version management overhead with zero benefit for a single app.
- *Xcode targets without SwiftPM* — works, but SwiftPM gives faster incremental builds and
  makes each target independently testable.
- *Ten separate packages* — the original form of this decision. Same enforcement, ten
  manifests, slower resolution. Refined during M0 once the enforcement turned out to be
  identical.

**Where the check runs — also settled in M0.** Not as an Xcode build phase: it scans the
whole repo, which user-script sandboxing correctly forbids, and `swift package dump-package`
would add seconds to every incremental build. It runs at the git **pre-commit hook**
(`Tools/install-hooks.sh`) and in `Tools/preflight.sh` — the commit is the moment a violation
would become permanent, which is the right granularity.

**Consequences.** The compiler enforces architecture. Each package tests in isolation. Faster
incremental builds. Cost: some ceremony making types public, and occasional friction when
something needs to move between packages.

**Reversal cost.** Low — packages can be merged trivially. Splitting later is the hard
direction, which is why it's done up front.

---

## ADR-006: On-device Core ML embeddings

**Context.** Need embeddings for retrieval, mistake clustering, and item deduplication. High
volume (200k+ chunks), privacy-relevant, must work offline.

**Decision.** A **bge-small-en-v1.5-class model (384 dims, ~33M params) converted to Core
ML**, running on the Neural Engine.

**Rejected.**
- *Cloud embedding APIs* — recurring cost, requires network for search, and sends every
  document you own to a third party. Fails the offline requirement outright.
- *Apple `NLEmbedding`* — free and built in, but word-level and substantially weaker for
  semantic passage retrieval.
- *A larger model (768/1024 dims)* — 2–3× the storage and compute for a modest retrieval gain
  on a personal corpus.
- *Ollama for embeddings* — works, but adds a process hop and a hard dependency on Ollama for
  core search functionality. In-process Core ML is faster and always available.

**Consequences.** ~500 chunks/s on the ANE. 153 MB for 200k vectors at fp16. $0 forever.
Fully offline. Cost: a 65 MB bundled model, and changing the model later means re-embedding
the corpus (~8 minutes, handled as a background job).

**Reversal cost.** Medium — swapping models means a re-embedding pass, which is designed for.

---

## ADR-007: Out-of-process local inference (Ollama)

**Context.** Local LLM needed for the free tier and offline operation. The app has a 180 MB
idle memory budget.

**Decision.** **Ollama over `localhost` HTTP.** LM Studio supported through the same
OpenAI-compatible adapter.

**Rejected.**
- *MLX Swift in-process* — genuinely appealing: no external dependency, tighter integration.
  But a 7B model adds 4–8 GB to the app's resident set, and the app's memory profile becomes
  hostage to model choice. It also means implementing model download, quantisation, and
  lifecycle management — all of which Ollama already does well.
- *llama.cpp linked directly* — same memory problem, plus a C++ dependency and build
  complexity.
- *No local inference* — loses the free tier and offline AI entirely. The ~85%-free economics
  depend on this.

**Consequences.** App memory stays under budget regardless of model size. The OS can page and
evict the model independently. Model management is free. Costs: an external dependency the
user installs, an HTTP hop (~1 ms, irrelevant next to inference time), and a failure mode
when Ollama isn't running — mitigated by health checks and routing around it.

**Reversal cost.** Low. `ModelProvider` is one protocol; an `MLXProvider` slots in beside
`OllamaProvider` without touching anything else.

---

## ADR-008: Brute-force vector search before an index

**Context.** Semantic search over up to ~200k chunks. Options range from a linear scan to a
full vector database.

**Decision.** **Memory-mapped fp16 matrix + Accelerate `vDSP` brute-force cosine.** No index,
no vector database.

**Rejected.**
- *sqlite-vec / sqlite-vss* — a C extension to build, link, and maintain, plus a custom
  SQLite build. For a corpus where a linear scan takes 12 ms.
- *HNSW (via a Swift or C library)* — index build time, memory overhead, recall loss, and
  staleness on insert. All for a speedup that isn't needed.
- *Embeddings as SQLite BLOBs* — every scan pulls vectors through the pager, evicting hot
  metadata pages from cache. Worse on both counts.
- *A vector database (Chroma, Qdrant, …)* — a server process for a single-user desktop app.

**Numbers.** 200k × 384 fp16 = 153 MB. `vDSP` dot products over a contiguous mmap'd matrix:
**~12 ms**, well inside the 150 ms hybrid-search budget which is dominated by FTS5 and
reranking anyway.

**Consequences.** Zero dependencies, zero index maintenance, perfect recall, no staleness,
no build step. The file is regenerable from the database, so it needn't be backed up.

**Revisit at ~500k chunks**, where the scan approaches 30 ms and an index starts to earn its
complexity. That's a 2,500-document library — unlikely, and a good problem to have.

**Reversal cost.** Low — `VectorStore` is one protocol.

---

## ADR-009: Append-only event journal

**Context.** The brief asks to "track everything". Analytics needs are certain to change over
years.

**Decision.** An append-only `event` table as the source of truth for all analytics. Rollups
and mastery are **projections**, fully rebuildable from it.

**Rejected.**
- *Compute metrics on demand from domain tables* — slow, and structurally unable to answer
  questions about states that no longer exist ("what was my mastery when I attempted this?").
- *Full event sourcing for domain state too* — triples complexity for no benefit. Domain
  tables stay plain mutable state; only *history* is event-sourced.
- *A separate analytics store* — a second database to keep consistent, for one user.

**Consequences.** Any metric can be invented retroactively over years of existing history.
Projections can be rebuilt after a bug. Sync (if ever built) becomes tractable because the
evidence is immutable and unioning. Costs: ~20 MB/year, a write per action, and the
discipline of writing events consistently.

**This is a bet** (see [17 § W1](17-risks-and-weaknesses.md#w1--the-event-journal-is-a-bet)).
It pays off only if you later want metrics you didn't anticipate. Given a five-year horizon,
the odds strongly favour taking it.

**Reversal cost.** Low to stop writing events; the historical data would simply stop growing.

---

## ADR-010: Two-tier undo

**Context.** "Every destructive action should support Undo and, where appropriate, Redo."

**Decision.** **Two independent tiers.** (1) `UndoManager` for text editing inside fields —
free, native, expected. (2) An application-level `change_log` journal of inverse operations
for all data mutations, plus soft deletes.

**Rejected.**
- *`UndoManager` alone* — in-memory only. It doesn't survive relaunch, which is exactly when
  you most want undo ("I deleted that skill yesterday").
- *Hard deletes with a confirmation dialog* — confirmation dialogs are worse UX than undo and
  don't actually prevent mistakes.
- *Full temporal tables / bitemporal schema* — enormous complexity for a personal app.
- *Snapshot-based undo (copy the DB before each action)* — simple but wasteful and slow.

**Consequences.** Undo survives quit and crash. Every destructive action shows an inline undo
affordance rather than a confirming dialog — there are exactly three confirmation dialogs in
the entire app. Costs: every destructive operation must go through `UndoCoordinator.perform`,
and soft-deleted rows need a purge job.

**Reversal cost.** Medium — pervasive but mechanical.

---

## ADR-011: FSRS over SM-2

**Context.** Spaced repetition scheduling is the core of long-term retention, and it's the
algorithm most responsible for whether the app works.

**Decision.** **FSRS (v5 or later)**, validated against the published reference test vectors.

**Rejected.**
- *SM-2 (Anki's classic algorithm)* — simple and well known, but consistently outperformed by
  FSRS in large-scale comparisons on the same review logs. It also lacks an explicit memory
  model, so it can't answer "what's the probability I remember this right now" — a value this
  app uses in mastery scoring.
- *Leitner boxes* — too coarse.
- *A custom scheduler* — inventing a scheduling algorithm when a well-validated open one
  exists, with reference vectors to test against, would be the wrong kind of ambition.

**Consequences.** Better retention for the same review load, or the same retention for fewer
reviews. An explicit retrievability function `R(t)` that feeds directly into
`concept_mastery.retention_est`. Personal parameter optimisation available after 1,000
reviews. Costs: more state per card (stability, difficulty, state) and a more complex
implementation — mitigated entirely by the reference vectors, which make it a test-driven
port rather than a research project.

**Reversal cost.** Low — the `review` log stores everything needed to reschedule under any
algorithm.

---

## ADR-012: Elo for adaptive difficulty

**Context.** Need a learner ability estimate and an item difficulty estimate, from a single
user's data, usable from the very first session.

**Decision.** **Elo rating** for both learner (θ per concept) and item, with a K-factor that
decays as evidence accumulates.

**Rejected.**
- *IRT (2PL/3PL)* — the psychometrically correct answer, and unusable here. Calibrating item
  parameters requires hundreds of responses *per item* across *many* learners. With n=1 there
  is no such data, ever.
- *Raw accuracy percentage* — ignores item difficulty entirely, so 80% on easy items looks
  identical to 80% on expert items.
- *Bayesian Knowledge Tracing* — designed for well-defined skills with clean binary
  observations; awkward for a heterogeneous item set with partial credit.
- *Trusting the model's declared difficulty* — a prior at best; models are poorly calibrated
  about difficulty relative to a specific learner.

**Consequences.** Works from attempt one. Interpretable (a 400-point gap = ~91% expected
success). Self-correcting: item ratings drift toward empirical difficulty regardless of what
the generator claimed. Costs: noisy at small n — mitigated by displaying `theta_se` as a
band and suppressing mastery below 8 attempts
([17 § W2](17-risks-and-weaknesses.md#w2--elo-is-not-the-right-psychometric-model-just-the-practical-one)).

**Reversal cost.** Low — every attempt is stored with `theta_before`/`theta_after`, so any
ability model can be recomputed from the raw log.

---

## ADR-013: Defer multi-device sync

**Context.** The brief asks for offline sync. Sync means two different things
([11 § 1](11-offline-and-sync.md#1-two-different-problems)).

**Decision.** Build **offline-first operation with a durable job outbox** (problem A) as
core. **Defer multi-device convergence** (problem B) entirely, behind encrypted portable
backups.

**Rejected.**
- *Build CloudKit sync now* — 4 weeks, the highest ongoing bug surface in the app, and a real
  risk of corrupting FSRS state (the most valuable data) through naive merge. Possibly zero
  value if you learn on one machine.
- *Put the SQLite file in iCloud Drive* — genuinely dangerous. WAL corruption and silent
  conflict copies are real data-loss vectors.
- *Never support sync* — forecloses a reasonable future need.

**Consequences.** Four weeks saved and the largest complexity risk avoided. Encrypted backups
cover new-machine and disk-failure scenarios. **Nothing is foreclosed**: `uuid` columns exist
on all user-visible entities, and the event-journal architecture means the eventual sync
design (sync immutable evidence, derive state locally) is already supported by the schema.

**Reversal cost.** 3–4 weeks when needed. Gated on Open Decision D1
([17 § 6](17-risks-and-weaknesses.md#6-decisions-made-11-august-2026)).

---

## ADR-014: Closed capability set, no agent loop

**Context.** An obvious design would give the model tools and let it act. That's the
fashionable architecture.

**Decision.** A **closed, hand-written set of ~15 capabilities**, each with typed input and a
schema-validated output. No dynamic tool registry, no agent loop, no model-initiated actions.

**Rejected.** *Tool-using agent* — more flexible, and: an unbounded prompt-injection blast
radius (retrieved documents are untrusted), unpredictable cost, non-deterministic behaviour
that can't be evaluated against golden sets, and much harder debugging.

**Consequences.** Every AI interaction is predictable, evaluable, cost-bounded, and cacheable.
Prompt injection's worst case is a bad paragraph, not an action
([14 § 5](14-security.md#5-prompt-injection)). Cost: adding a capability is a deliberate act
(one protocol conformance, one routing entry, one prompt file, one eval set) rather than a
prompt tweak. That friction is a feature.

**Reversal cost.** Low to add capabilities; high to move to an agent architecture.

---

## ADR-015: Pedagogy in Swift, not in prompts

**Context.** What to study next, how hard, when to review, when to stop drilling — these could
be model decisions or code decisions.

**Decision.** **All pedagogical decisions are deterministic functions in `LearningCore`.** The
model explains, generates, and grades. It never decides.

**Rejected.** *"Let the model figure out what to teach"* — appealing in a demo, and it
produces: recommendations that contradict the on-screen data, non-reproducible behaviour,
cost on every decision, no offline capability, and nothing that can be unit-tested.

**Consequences.** Scheduling and selection are testable, deterministic, free, instant, and
work offline. Model changes don't change what you study. Every recommendation is explainable
because it was computed. Cost: the algorithms must actually be written, and they're less
flexible than a model's judgement.

**This is the decision that most defines the app.** It's the difference between a learning
system and a chat wrapper.

**Reversal cost.** High and undesirable.

---

## ADR-016: Verification before mastery contribution

**Context.** AI-generated items are sometimes wrong. Mastery estimates drive everything
downstream.

**Decision.** Items carry a **verification status**. Only items at `cross_model` or above
contribute to θ and mastery. `unverified` items are practisable but visibly badged.

**Rejected.**
- *Trust generation* — poisons the mastery model, which poisons every recommendation.
- *Require verification before an item can be shown at all* — blocks sessions on background
  work, and offline generation becomes useless.
- *Human review of everything* — you'd stop using the app in a week.

**Consequences.** Mastery estimates rest on checked content. Practice volume stays high
because unverified items are still usable. Per-model rejection rates become a routing signal.
Cost: one extra free-tier request per item and additional pipeline complexity — the largest
single consumer of quota, and worth it (see [10 § 4](10-model-routing.md#4-routing-table)).

**Reversal cost.** Low — it's a column and a filter.

---

## ADR-017: Structured learner traits over a memory blob

**Context.** "The AI should become smarter about me over time." The obvious implementation is
a free-text memory the model maintains.

**Decision.** **Structured traits** with value, confidence, evidence count, source, and decay,
each backed by linked evidence rows. Enforced by a trigger: no trait without evidence.

**Rejected.** *Free-text memory blob* — untraceable, uneditable, accumulates contradictions,
drifts silently, and cannot be corrected when wrong. After six months it contains claims
about you that neither you nor the system can justify.

**Consequences.** Every belief is inspectable, editable, deletable, and evidenced (S11).
Confidence gates injection into prompts, so weak inferences don't steer the tutor. Decay
means stale beliefs fade. Cost: more schema, an update rule to maintain, and traits that are
narrower than free text can express.

**This is the trust contract of the app.** Without it, letting a system form beliefs about
you isn't reasonable.

**Reversal cost.** Medium.

---

## ADR-018: Prompts as versioned files

**Context.** Prompts change often, materially affect quality, and their effects are hard to
reason about without measurement.

**Decision.** Prompts live in `prompts/` as versioned Markdown, are hashed, are user-
overridable, and every `ai_call` records the version used.

**Rejected.** *String literals in Swift* — can't diff meaningfully, can't override without a
rebuild, can't attribute a quality regression to a specific change, can't reproduce an old
output.

**Consequences.** Prompt changes are reviewable diffs gated by evals. Any historical output is
reproducible. The user can edit prompts — appropriate for a personal tool, and the app shows a
"modified" badge with a diff against the bundled version. Cost: a template loader and a
rendering step.

**Reversal cost.** Low.

---

## ADR-019: No table-level database encryption

**Context.** "Encrypt sensitive local data" is a stated requirement.

**Decision.** Rely on **FileVault + App Sandbox** for data at rest. **Encrypt backups** with
ChaCha20-Poly1305. Keys in the Keychain. SQLCipher available as an opt-in build flag but off
by default.

**Rejected.** *SQLCipher by default* — a C dependency (breaking the ≤4 budget), 5–15% query
overhead, and a passphrase problem: stored in the Keychain, it protects against roughly the
same attacker the sandbox already handles; prompted on launch, it's a daily tax on a
personal app.

**Consequences.** No performance cost, no dependency, no passphrase friction. Backups — the
thing most likely to leave the machine — are always encrypted. A launch-time check informs
the user if FileVault is off.

**This is the most debatable decision in this set** and is flagged as such in
[14 § 3](14-security.md#3-data-at-rest). If the threat model changes, the `Persistence`
package is the only affected code.

**Reversal cost.** Low-medium — one flag plus a migration.

---

## ADR-020: No telemetry, no crash reporting service

**Context.** Standard practice is to instrument an app to find problems.

**Decision.** **Zero outbound telemetry.** Local `OSLog` + signposts + an in-app Diagnostics
pane. No Sentry, no Crashlytics, no analytics SDK, no update ping.

**Rejected.** *A crash reporting service* — genuinely useful in general, and here the entire
user base is the developer, sitting at the machine, able to read the local logs.

**Consequences.** The privacy claim in [14 § 11](14-security.md#11-privacy-posture) is
absolute and verifiable: the only outbound requests are to model providers you configured,
and the egress log proves it. One fewer dependency. Cost: no crash aggregation — which costs
nothing at n=1.

**Reversal cost.** Trivial, and it won't be reversed.

---

## ADR-021: Zero spend, local and free-tier only

**Context.** The budget decision was *"local or free models only."* Not "cheap" — **$0**.
This is a harder constraint than a low ceiling and it changes the routing layer's shape.

**Decision.** **No paid inference, ever.** Three sources only:

1. **T0 on-device** — Core ML embeddings, `NaturalLanguage`, deterministic Swift. Unlimited.
2. **T1 local** — Ollama / LM Studio. Unlimited, private, offline.
3. **T2 free-tier cloud** — provider free tiers (Gemini free tier, Groq, OpenRouter `:free`
   models, and similar). **Rate-limited, not billed.**

**T3 disappears.** There is no free frontier tier.

**The constraint changes from dollars to quotas.** A $15 ceiling is a scalar you subtract
from; a free tier is a set of independent RPM / RPD / TPM windows per provider that refill on
their own schedules. So:

- `CostLedger` becomes **`QuotaLedger`**: per-provider request and token counters over
  sliding minute and day windows, persisted, restored on launch.
- Routing gains a **quota-availability filter** and prefers the provider with the most
  headroom, not the cheapest.
- A **hard $0.00 authorisation gate** sits at the transport layer next to the private-data
  egress check ([14 § 4](14-security.md#4-egress-control)). Any model whose configured cost
  is non-zero cannot be dispatched to. Structurally impossible, not merely discouraged.
- 429 handling becomes a **first-class routing signal** rather than an error: exhausted
  provider → next free provider → local → defer.

**Rejected.**
- *A small paid ceiling ($5)* — would restore T3 for the handful of calls that most benefit
  (concept graphs, roadmaps). Rejected per the decision; the mitigations below cover it.
- *Local-only, no cloud at all* — simpler and more private, but an 8B model generating
  practice items is meaningfully worse than a free-tier Flash-class model. The free tier is
  worth the complexity.

**Consequences — the honest accounting:**

| | Effect |
|---|---|
| ✅ Cost | Exactly $0, permanently. No meter to watch, no bill to fear |
| ✅ Discipline | Forces the "smallest capable model" principle to be real rather than aspirational |
| ⚠️ Quality | Concept graphs and roadmaps lose the frontier tier. They get one-off, editable, seed-graph-backed treatment instead ([10 § 6](10-model-routing.md#6-degradation-ladder)) |
| ⚠️ Throughput | Item generation is bounded by daily request quotas. The Provisioner becomes more important, and batching moves from 5 to 8 items per call |
| ⚠️ **Privacy** | **Free tiers commonly permit the provider to train on your data.** This is the real cost, and it's a privacy regression against the paid alternative — see [14 § 4](14-security.md#4-egress-control) |
| ⚠️ Stability | Free tiers change terms, limits, and availability with no notice. Health checks and multi-provider fallback stop being nice-to-have |
| ✅ Synergy | Free curated problem sources (Codeforces, Exercism, Project Euler) become *more* valuable, because they reduce generation load. Promoted in the roadmap |

**The privacy point deserves emphasis.** Under a paid tier, most providers contractually
exclude API data from training. Under a free tier, many do not. The app's response:

- Every provider carries a **`trains_on_data`** flag, shown in Settings and in the egress log.
- **Private documents already never leave the device** — that gate is unchanged and is now
  doing more work.
- A new **"treat free-tier providers as public"** posture is the default: anything routed to
  a training-enabled free tier is assumed to be readable by that provider.

**Reversal cost.** Trivial. `QuotaLedger` keeps cost accounting alongside quota accounting;
raising the ceiling above `$0.00` re-enables paid routes and T3 with one setting.

---

## Decision summary

| ADR | Decision | Confidence | Reversal cost |
|---|---|---|---|
| 001 | SwiftUI + AppKit escape hatches | High | Low |
| 002 | macOS 26.0 + forward-compat rules | High | Trivial |
| 003 | GRDB over SwiftData | High | Medium |
| 004 | MVVM over TCA | High | High |
| 005 | Local SwiftPM packages | High | Low |
| 006 | Core ML embeddings | High | Medium |
| 007 | Out-of-process local inference | High | Low |
| 008 | Brute-force vector search | High | Low |
| 009 | Event journal | Medium-high *(a bet)* | Low |
| 010 | Two-tier undo | High | Medium |
| 011 | FSRS | High | Low |
| 012 | Elo | Medium *(practical, not ideal)* | Low |
| 013 | Defer sync | High | 3–4 weeks |
| 014 | Closed capability set | High | Low |
| 015 | Pedagogy in Swift | **Highest** | High |
| 016 | Verification gate | High | Low |
| 017 | Structured traits | High | Medium |
| 018 | Versioned prompt files | High | Low |
| 019 | No DB encryption | Medium *(most debatable)* | Low-medium |
| 020 | No telemetry | High | Trivial |
| 021 | Zero spend — local + free tier | High *(user decision)* | Trivial |
| 022 | Diagnostic probes are not items | High | Low |
| 023 | The model orders; the app schedules | High | Trivial |

---

## ADR-022: Diagnostic probes are their own thing, not `item` rows

**Context.** M3 needs the diagnostic to ask questions and record answers. `docs/04 §4.4`
models the diagnostic as a `session` with `kind = 'diagnostic'` whose answers are `attempt`
rows against `item` rows — but `session`, `item`, and `attempt` all arrive in M4. Waiting
would mean shipping M3 with no placement at all; building M4's item pipeline early would mean
designing it before the session engine that shapes it.

**Decision.** A diagnostic probe is a separate, smaller type (`DiagnosticProbe`), stored as
JSON on `diagnostic_run`, with answers in `diagnostic_response`.

The justification is not only scheduling. **A probe is genuinely not an item**: it is asked
once, never reviewed, never becomes a card, never enters the Elo pool, and its entire value
is the number it produces. Giving it the full item schema — options, tests, verification
tier, concept links, provenance — would model a thing it isn't.

The probe pool is stored verbatim so a resumed run offers the same questions in the same
order. A diagnostic that resumed with different questions would be a different measurement.

**Consequences.** `FR-DIA-04`'s capture (correctness, latency, confidence) is durable now,
per `CLAUDE.md` invariant 3. When M4 lands, `diagnostic_run` gains a nullable `session_id`
by `ALTER TABLE` and the diagnostic becomes a session kind for reporting purposes; the probe
tables stay. Probes are generated through the existing `generate_items` capability rather
than a seventeenth entry in the closed registry (ADR-014) — same capability, narrower prompt.

**Also deferred:** `plan_item.session_id`, which `docs/04 §4.3` gives a foreign key to
`session`. GRDB runs with `foreign_keys = ON`, so declaring a reference to a table that does
not exist yet fails at the first insert rather than at creation — a trap that would surface
months later as a plan bug. M4 adds the column additively.

---

## ADR-023: The model proposes an order; the app always owns the calendar

**Context.** `generate_roadmap` could plausibly return a finished schedule — dates, days,
minutes per day. It is the obvious shape for the output and the one a model will happily
produce if asked.

**Decision.** The model returns an **ordered list of steps and a rationale, and nothing
else**. `RoadmapBuilder.plan` packs that order into days against the real minute budget,
rest days, and horizon.

Two reasons. Models are unreliable at arithmetic over many small constraints, and a plan
whose days do not add up is worse than no plan — it is wrong in a way that looks right.
And the packing has to work identically on the `computeLocally` path, which is where this
capability lands whenever there is no quota, no network, or no model. Having one scheduler
means the offline plan and the generated plan are the same artifact, differing only in order.

**One check is not waivable:** an order that teaches a concept before its prerequisite is
rejected outright and the algorithmic order is used instead, with the rejection surfaced.
The app already knows a correct order, so there is nothing to gain from shipping a broken
one — see `RoadmapGenerator.Source.modelRejected`.

**Consequences.** The prompt explicitly forbids assigning dates. Provenance is stored
(`roadmap.generated_by` is `NULL` for the algorithmic path) and shown on S15, because "a
model ordered this" and "arithmetic ordered this" deserve different scrutiny from the user.

## ADR-024: Mistake clustering runs on lexical similarity plus taxonomy, not embeddings

**Context.** `PatternClusterer` (`FR-MIS-04`) takes each mistake as a vector and requires
**both** cosine similarity above 0.82 **and** taxonomy agreement. Nothing produces the
vectors. The `embed` capability sits in the registry at `onDevice` and is unimplemented, so
clustering has had no input since the day it was written.

**Two on-device options were measured rather than assumed, and both fail today.**

`NLEmbedding.sentenceEmbedding(for: .english)` is available on this machine, needs no
download and costs nothing — the exact shape `onDevice` describes. Its 512-dimension vectors
separate mistakes far too weakly to use:

| | cosine |
|---|---|
| two ways of saying the same misunderstanding | **0.559** |
| an unrelated mistake about the same topic | **0.441** |

Both sit far below the 0.82 threshold, so wiring it in would produce **zero patterns and no
error** — the worst available outcome, and one that looks like "you have no recurring
mistakes" rather than like a bug. The usable separation is 0.12, which is thin enough that
recalibrating the threshold would be fitting it to three sentences.

Ollama's embedding endpoint is the other route and is not reachable either: no embedding
model is pulled, and the server answers `/api/embed` with *"This server does not support
embeddings"*. It needs a deliberate setup step — a model download and a server flag — which
is a requirement to state, not something to depend on silently.

**Decision.** Cluster on **lexical similarity plus the taxonomy conjunction**, and keep
`PatternClusterer` exactly as it is. It consumes `[Double]` and compares by cosine; it does
not care what produced the vector. A deterministic token/character n-gram vectoriser is a
drop-in that keeps `LearningCore` pure and deterministic, needs no model, and works on the
short summaries these actually are — where near-duplicate mistakes share most of their
tokens and score high.

The taxonomy conjunction is what makes this defensible rather than a downgrade. The failure
the clusterer's own comment worries about — merging *"misread the question about binary
search"* with *"misunderstood binary search"*, which share almost every word and are opposite
problems — is caught by the category having to match, not by the embedding being clever.
Lexical similarity is weaker than a good sentence embedding at recognising paraphrase; it is
not weaker at the thing that would produce a *wrong* pattern.

**Consequences.** Patterns will under-merge: two mistakes describing the same
misunderstanding in different words stay separate. That is the failure this design already
prefers — "a pattern that merges two unrelated errors is worse than two patterns that should
have merged: the first tells you something false about yourself, the second just tells you
less than it could."

### Built and measured, 18 Aug 2026

`LexicalVectoriser` — hashed term frequencies over words plus character 4-grams, L2
normalised, FNV-1a rather than `String.hashValue` because that is seeded per process and
would have put the same summary in a different bucket on every launch.

**The threshold was derived, not chosen.** Over realistic summaries, n=6 per arm:

| pair | min | p50 | max |
|---|---|---|---|
| two phrasings of one misunderstanding | 0.196 | 0.529 | 0.654 |
| different misunderstandings, same category | 0.030 | 0.100 | 0.270 |

The ranges overlap, so no threshold separates them and the only question is which way to
fail. Sorted, the same-idea scores are 0.196, 0.435, 0.529, 0.534, 0.654 — the 0.196 pair
cannot be caught without dropping under the different-idea maximum, so it is given up. That
leaves one clear gap, **0.270 to 0.435**, and the threshold sits at its midpoint: **0.35**.
A first attempt put it at 0.45 by eye, which silently discarded the genuine 0.435 pair while
looking deliberate. The margins are about 0.08 either side and the sample is small; re-measure
as real summaries accumulate.

**A second finding changed the design.** Mistakes categorised by `MistakeHeuristic` are
**excluded from clustering entirely**. A heuristic summary describes how something was
answered — "Answered in 6s, faster than your 45s median, marked 5/5 confident" — not what
was misunderstood, and two of them for unrelated mistakes score **0.785–1.000** against each
other, with a pair differing only in the confidence digit scoring exactly 1.000. Clustering
them would collapse everything no model read into one confident, fabricated pattern, and on
this machine that is most mistakes. This is not a workaround for a weak vectoriser: there is
no description of the mistake in that text, so there is nothing to group.

### Run against the real model, 18 Aug 2026 — and the calibration was wrong

`M6FlowLiveTests` put eight real wrong answers through `classify_mistake` on `qwen3:8b`.
**Five unrelated mistakes clustered into one pattern.**

The cause was not the threshold. The prompt asks for the false belief as *"treated X as if it
were Y"*, and the model complies literally — every summary it produced opened with `treated`
and most contained `as if it were`. The calibration above used hand-written summaries whose
phrasing varied, so the shared template never appeared in it. Across the 28 pairs of real
summaries, all unrelated:

| | median | max | at or above 0.35 |
|---|---|---|---|
| unweighted | 0.303 | 0.599 | **11 of 28** |
| IDF fitted to the corpus | 0.027 | 0.152 | **0 of 28** |

A genuine same-idea pair still scores 0.865 weighted. So `LexicalVectoriser.weights(over:)`
discounts whatever every summary happens to share, and callers that cluster must pass them —
which matters because the prompt will change and the next template would otherwise bring the
bug straight back.

**The discount scales with corpus size, and that is not caution.** IDF says "this term is
everywhere, so it carries no meaning", and with two summaries every shared term is everywhere
— including the ones that are the whole reason the two belong together. Full IDF on a corpus
of two crushed exactly those, and two integration tests caught it; the unit test written for
that case had asserted only `> 0`, which was far too weak to notice.

**Clustering re-runs over the whole set, not the unassigned remainder.** Clustering only
mistakes with no `pattern_id` meant a pattern could never grow — the third instance arrived
alone, never reached `minimumMembers`, and stayed unassigned forever while its pattern sat
frozen at two. The pattern's uuid is therefore keyed on its **earliest member** rather than
its membership, which changes every time it grows.

`embedding_id` and `centroid_id` are in `v007` and stay NULL, so switching to real embeddings
later is a call-site change and a re-cluster, not a migration. When it happens, the threshold
must be re-measured against that embedding's distribution rather than inherited — 0.82 was
chosen for embeddings that separate paraphrase sharply, and this ADR exists because it was
nearly inherited by something that does not.

---

---

**The three that matter most:** ADR-015 (pedagogy in code) defines what the app *is*.
ADR-009 (event journal) determines what it can become. ADR-004 (MVVM) determines whether it
stays maintainable by one person.

**The one with the sharpest trade-off:** ADR-021. It makes the app free forever and it means
your study content may be used to train someone's model. Private documents are exempt by
construction; everything else is a considered trade.
