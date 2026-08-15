# Praxis — working context

Personal AI learning OS for macOS. Single user, local-first, zero AI spend.
Full design in [`docs/`](docs/) — **read only the section you need**, not the whole set.
Settled decisions live in [`docs/19-decision-log.md`](docs/19-decision-log.md); don't
re-litigate them, and don't re-derive rationale that's already written down.

## Current state

**M4 — Session engine + code: built, not yet dogfooded.** See
[`docs/16-roadmap-and-milestones.md`](docs/16-roadmap-and-milestones.md).

M4 shipped: `AbilityScale` (the one 400-point logistic, shared with the diagnostic) ·
`EloRater` · `SessionPolicy` · `SessionPlanner` + `Interleaver` · `Item`/`Attempt` and the
verification ladder · schema `v005` (session, session_segment, session_checkpoint, item,
item_option, item_concept, item_test, attempt, and `plan_item.session_id` deferred from
v004) · `SessionRepository` · `ItemRepository` · `SessionItemGenerator` · `FreeTextGrader` ·
S01 Today live · S02 Session · S02c code segment · `CodeRunner` + `SandboxProfile` +
`ItemVerifier` (the `executed` tier) · `SessionStore` running the loop.

**Verified:** 497 tests. Full preflight green. Crash harness at 200 iterations against v005
(449,932 durable writes, zero corruption, zero lost writes). The sandbox's refusals are
verified against the real kernel, not just diffed.

**Still open before M4 can be called done:**

1. **The acceptance criterion is a dogfooding run** — a real 25-minute DSA session with
   accuracy in the 75–90% band. Nobody has run one.
2. **No screen has ever been looked at**, in M3 or M4. Screen capture isn't available in the
   agent session. Every screen model is tested; no pixel is.
3. **Reads are not confined in the sandbox** ([`docs/14 § 7`](docs/14-security.md) records
   why and what bounds it). Requiring a Homebrew Python instead of the Xcode shim is the
   likely route if that matters.
4. **The code editor is a plain `TextEditor`**, not the TextKit 2 bridge `docs/16` asks for.
   Invisible at exercise size, visible on a long file.

### What M4 taught, and it is the same lesson twice

**A requirement can be fully unit-tested and still not happen.** Twice in M4 something was
computed correctly, tested thoroughly, and then never consumed: the in-session difficulty
band (`FR-SES-06`) was derived from the streak and discarded, and `ItemVerifier` was built,
tested, and called from nowhere. Both had green tests. `Tests/AppShellTests` exists because
of this — it drives the real composition root and asserts what reached the database.
**Grep for callers before believing a feature is wired.**

**M3 — Diagnostic & roadmap: complete.**

M3 shipped: `DiagnosticProbe`/`ProbeOutcome`/`DiagnosticResponse` · `DiagnosticEngine`
(Fisher-scoring θ updates, max-information selection with a coverage term, three-way
termination plus pool exhaustion) · `PlacementCalculator` (per-concept θ shrunk toward the
overall estimate, DAG propagation with provenance, tested/inferred kept apart) ·
`RoadmapBuilder` (the T0 ordering and the day packer) · `ConceptGraphDraft` +
`ConceptGraphNormalizer` (dedup, edge resolution, cycle repair, every repair reported) ·
schema `v004` (roadmap, roadmap_node, plan_day, plan_item, diagnostic_run,
diagnostic_response) · `RoadmapRepository` · `DiagnosticRepository` ·
`ConceptGraphGenerator` · `RoadmapGenerator` · `ProbeGenerator` · S19, S05, S15, S14 ·
`PlanningStore` and `ChatStore` wiring the flow end to end.

Two decisions worth knowing before touching this: probes are deliberately **not** `item`
rows ([ADR-022](docs/19-decision-log.md#adr-022-diagnostic-probes-are-their-own-thing-not-item-rows)),
and the model may reorder a roadmap but **never** schedules it
([ADR-023](docs/19-decision-log.md#adr-023-the-model-proposes-an-order-the-app-always-owns-the-calendar)).

**Verified:** 316 tests. Crash harness green at 200 iterations (249,936 durable writes).

`M3FlowLiveTests` runs the whole flow against a real model and prints every artifact — the
fastest way to judge generation quality. **Opt-in, and deliberately outside preflight**: its
result depends on what the model returns that day, and a milestone gate that depends on a
model's mood is a gate that gets switched off.

```bash
PRAXIS_RUN_FLOW=1 swift test --package-path Packages/PraxisKit --filter M3FlowLiveTests
```

**Dogfooded 12 Aug 2026:** the flow completes in ~4.5 minutes of model time and every
structural guarantee holds.

**Measured properly 13 Aug 2026 (n=9), and it overturned the dogfooding conclusions.**
`Tools/run-evals --capability generate_concept_graph --repeat 3` scores edges and coverage
rather than whether concept names look plausible. Edge density averages **1.11 but ranges
0.50–3.00 on identical input**, so the sparse graph that day was the bottom of a sixfold
spread, not the model's behaviour. Direction is **92%** — inversion is real but rare, which
is worse than either extreme: too infrequent to catch in review, common enough to hit, and
invisible to cycle repair because an inverted edge is acyclic.

**The stable failure is coverage: 15%.** The model omits the core of the subject — DSA at
"interview depth" came back as *Variables, Control Flow, Loops, Conditionals* with no dynamic
programming, BFS, DFS, or shortest paths — and pads to `target_count` with near-duplicates
(*actor isolation rules / exceptions / testing / patterns / best practices / debugging*).
A prompt revision (`generate_concept_graph_v2.md`, kept unshipped as the record) made it
worse: the model padded with compound qualifiers instead. **The prompt is not the lever at
8B.** Concept selection is what a better model buys, which is why `generate_concept_graph` is
the place to spend free-tier T2 quota — it runs once per skill.

> **Read any single generation with suspicion.** Three conclusions were drawn from n=1 in two
> days and all three were wrong. `--repeat N` exists for this, and the graph eval reports
> density as a range so a wide spread cannot hide inside a mean.
> Full write-up in [`docs/17 § R3`](docs/17-risks-and-weaknesses.md).

**Measured:** `qwen3:8b` scores **30%** on `classify_mistake` against the 0.80 bar;
`llama3.2:1b` scores 20%. Both 10/10 on schema validity, so the contracts layer is fine and
an 8B model does not rescue that capability — see [`docs/17 § R7`](docs/17-risks-and-weaknesses.md).
That section also records a **measurement bug worth not repeating**: reasoning models spend
`maxOutputTokens` on thinking and return empty content, which arrives at the validator as
"not JSON" and looks exactly like a model that can't follow the contract.
`CompletionRequest.allowsReasoning` now defaults to `false` for that reason.

M2 so far: schema `v003` (provider, model, quota_usage, ai_job, ai_call, response_cache) ·
`CapabilityID`/`ModelTier`/`DataClass`/`DegradedBehaviour` · the closed 16-capability
`CapabilityRegistry` routing table · `DispatchGate` (the zero-spend and private-egress
refusals, in one pure function) · `QuotaLedger` (sliding windows, 429-as-routing-signal,
headroom-ordered candidates).

Also landed: `ModelProvider` protocol · `OllamaProvider` and `OpenAICompatibleProvider`
(covers LM Studio, DeepSeek, Groq, OpenRouter, Mistral, Together) · `ModelCatalogue` ·
`HealthCache` · `ModelRouter` with the full degradation ladder.

Also landed: `GeminiProvider` · `ProviderDispatcher` (the choke point) · `ResponseCache` ·
`PromptRegistry` · `OutputValidator` · `AIJobQueue` · `AIStore` · S17 Settings → AI Models ·
eval harness (`Evals/`, `Tools/run-evals`).

**Measured:** `llama3.2:1b` scores **20%** on `classify_mistake` against a 0.80 bar, with
10/10 schema validity. The contracts layer is fine; a 1B model cannot make the distinction.
Re-run against Qwen3 8B before trusting T1 for it — see
[`docs/17 § R7`](docs/17-risks-and-weaknesses.md).

**Live tests:** `OllamaLiveTests` runs against a real Ollama when one is reachable and skips
otherwise. Set `PRAXIS_TEST_MODEL` to use something other than `llama3.2:1b`.

**M1 — Knowledge spine: complete.**

M1 shipped: `Domain`/`Skill`/`Concept`/`ConceptEdge` · `ConceptGraph` (topological order,
cycle detection with weakest-edge repair, prerequisites, downstream distance, unlock and
frontier) · `Mastery` with availability-renormalised components · `MasteryCalculator` with
DAG propagation bounded by the weakest prerequisite · `BottleneckAnalyzer` · schema `v002`
with 12 seeded domains · `KnowledgeRepository` (cycle-refusing edges, depth maintenance,
undoable mutations) · `KnowledgeStore` · S03 Skill Overview · S04 Concept Detail · sidebar.

**Verified:** 111 tests. Crash harness still green at 200 iterations.
**Not verified:** the three screens' pixels. Their models are tested.

**M0 — Foundation: complete.**

M0 shipped: package skeleton with the dependency rule enforced · `AppDatabase` (WAL pool,
`writeDurable`, integrity check, checkpoint, incremental vacuum) · forward-only migrator +
`v001_foundation` · `SQLiteEventJournal` · `UndoCoordinator` + `change_log` replay (survives
relaunch) · `BackupService` (create → verify → compress → encrypt → prune → restore) ·
`KeyStore` · `LaunchSequence` + S20 recovery screen · signposts · design tokens ·
`check-deps` / `check-secrets` / `check-forward-compat` / `crash-harness` / `preflight` /
pre-commit hook.

**Verified:** 42 tests pass in 0.34 s. Crash harness: 200 `kill -9` iterations, 456,221
durable writes, zero corruption and zero lost writes (`NFR-REL-01`).

### ✅ Resolved — the GUI launch issue (M3)

**The app launches.** Verified 12 Aug 2026: store created under the container, all four
migrations applied, 12 domains seeded, a `recovery_performed` event journalled, and a clean
`SIGTERM` shutdown that checkpointed the WAL to zero.

The diagnosis: `AppEnvironment.live()` was never *hanging* — it was never being **called**.
`.task { await start() }` hangs off the window's content view, so if no window appears the
store is never created, and from outside that looks identical to a deadlock. A `sample` of
the process showed all three threads idle in the run loop with nothing blocked.

**Launch it through LaunchServices** — Finder, `open -a`, or Product ▸ Run. Executing the
binary directly (`.../Praxis.app/Contents/MacOS/Praxis`) starts a process that never creates
a window, which is expected AppKit behaviour and not a bug:

```bash
open -a "$(ls -d ~/Library/Developer/Xcode/DerivedData/Praxis-*/Build/Products/Debug/Praxis.app | head -1)"
```

**Still unverified: the pixels.** Screen capture isn't available in the agent session, so no
screen has been *looked at*. Every screen model is tested; that store creation happens at all
proves the window appeared and `RootView` was constructed, but layout and legibility are
unreviewed for S03, S04, S05, S15, S19, S14, and S17.

### Signing

There is **no code-signing identity on this machine** (`security find-identity -p codesigning`
→ 0 valid). The app is ad-hoc signed, which means macOS denies it Keychain access
(`errSecMissingEntitlement`). `KeyStore` detects this and falls back to a 0600 key file in the
container, reporting the degradation rather than hiding it. Adding an Apple ID in
Xcode ▸ Settings ▸ Accounts issues a free development certificate and restores Keychain
storage.

## Commands

```bash
xcodegen generate          # regenerate Praxis.xcodeproj after changing project.yml
swift build --package-path Packages/PraxisKit
swift test  --package-path Packages/PraxisKit
Tools/install-hooks.sh     # once, after clone — installs the pre-commit check
Tools/preflight.sh --fast  # architecture + secrets + build + tests, <90s
Tools/check-deps.swift     # module dependency rules + LearningCore purity
Tools/check-secrets.sh     # no API keys in source
Tools/preflight.sh         # everything, before a milestone closes
```

`Praxis.xcodeproj` is **generated**. Never edit it; edit `project.yml` and regenerate.

## Non-negotiable invariants

These cause silent, expensive damage if broken. Everything else is a preference.

1. **`LearningCore` imports only `Foundation`.** No SwiftUI, no GRDB, no I/O, no `Date()`,
   no `Int.random`. Pure, synchronous, deterministic. Time comes from an injected `Clock`;
   randomness from a seeded RNG. This is what makes "what does the review queue look like in
   90 days" a test instead of a guess.
2. **Feature targets never import each other.** Cross-feature navigation goes through the
   `Router` protocol. `Tools/check-deps.swift` enforces this at the pre-commit hook.
3. **The user's work is durable before the UI advances.** Attempt submission, review
   ratings, and session checkpoints use `Database.writeDurable` (`synchronous=FULL`).
   Everything else uses `write`.
4. **Every destructive action goes through `UndoCoordinator.perform`.** Soft-delete via
   `deleted_at` plus inverse ops in `change_log`. No hard deletes outside the purge job.
5. **No secret ever leaves the Keychain.** Not in the DB, not in `UserDefaults`, not in
   logs, not in backups. Wrap in `Redacted<T>` if it's near a log statement.
6. **Paid models are unreachable and private data never leaves the device.** Both gates live
   in the transport layer next to each other. Don't add a bypass, don't add a "just this
   once" path. ([ADR-021](docs/19-decision-log.md#adr-021-zero-spend-local-and-free-tier-only))
7. **Migrations are forward-only and additive.** Never edit a shipped migration. Add a new
   one. Every migration needs a fixture test against the prior version.
8. **The `event` journal is append-only.** No updates, no deletes, no foreign keys on it.
   Rollups and mastery are projections — rebuildable, never authoritative.

## Style

- **Swift 6 strict concurrency, full language mode.** No `@unchecked Sendable` without a
  comment justifying it. No completion handlers, no Combine — `async`/`await` and
  `AsyncSequence`.
- **No `try!`, no force unwraps** outside tests and invariants documented with a comment.
- ViewModels are `@MainActor @Observable` classes; views are structs that read them.
  **Nothing is computed in `body`** — derive in the ViewModel and cache.
- Infrastructure types are `actor`s. Domain types are `Sendable` value types.
- Repositories return domain types and write SQL. No query DSL over SQLite.
- Public API in package targets carries a doc comment. Match the density of surrounding code
  otherwise — this codebase is not heavily commented.
- Prompts live in `prompts/` as versioned files, never as string literals.

## Forward compatibility (hard requirement — [ADR-002](docs/19-decision-log.md#adr-002-deployment-target-macos-260-with-forward-compatibility-as-a-requirement))

Target is macOS 26 and it must survive macOS 27, 28, 29 without a rebuild:

- No private/undocumented API. No `NSClassFromString` against system classes.
- No behaviour gated on an OS version number except through `#available`.
- No dependence on undocumented layout metrics (toolbar heights, sidebar widths, insets).
- Semantic colours and materials only — never a hex that imitates a system colour.
- `@unknown default` on every switch over a system enum.
- Zero deprecation warnings at milestone close.

## Dependency budget

**One runtime dependency: GRDB.** Adding a second needs a written justification in the
decision log. XcodeGen is a build tool, not a runtime dependency.

## Working with me on this repo

- One milestone per session. Don't carry a finished milestone's context into the next.
- Point at doc sections (`04-data-model.md §4.1–4.4`), not whole documents.
- If a doc and the code disagree, the code is probably right and the doc needs updating —
  say so rather than silently following either.
