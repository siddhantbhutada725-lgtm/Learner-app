# Praxis — working context

Personal AI learning OS for macOS. Single user, local-first, zero AI spend.
Full design in [`docs/`](docs/) — **read only the section you need**, not the whole set.
Settled decisions live in [`docs/19-decision-log.md`](docs/19-decision-log.md); don't
re-litigate them, and don't re-derive rationale that's already written down.

## Current state

**M2 — AI spine: complete.** Next is M3 (diagnostic & roadmap). See
[`docs/16-roadmap-and-milestones.md`](docs/16-roadmap-and-milestones.md).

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
**Not verified:** the three screens have never been seen running — see the launch issue
below. Their models are tested; their pixels are not.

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

### ⚠️ Known issue — GUI launch on this machine

The app builds and signs, but since partway through the M0 session it launches without ever
creating its store: the process runs, no crash report, and `AppEnvironment.live()` never
completes. **It reproduces on the committed code that demonstrably worked earlier in the same
session**, and it persists with the sandbox disabled, after a clean DerivedData rebuild, after
`lsregister`, and after deleting the container — so it is environmental, not a code defect.
All logic is covered by the test suite and the crash harness, which exercise the same code
paths headlessly.

**Next step when picking this up:** run from Xcode (Product ▸ Run) — the console and the
`LaunchFailureView` will show the actual error immediately. A reboot is worth trying first;
this class of macOS launch weirdness usually clears.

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
