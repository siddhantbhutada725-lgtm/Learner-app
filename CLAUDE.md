# Praxis — working context

Personal AI learning OS for macOS. Single user, local-first, zero AI spend.
Full design in [`docs/`](docs/) — **read only the section you need**, not the whole set.
Settled decisions live in [`docs/19-decision-log.md`](docs/19-decision-log.md); don't
re-litigate them, and don't re-derive rationale that's already written down.

## Current state

**Milestone: M0 — Foundation**, partly done. See [`docs/16-roadmap-and-milestones.md`](docs/16-roadmap-and-milestones.md).

Landed: package skeleton with the dependency rule enforced · `AppDatabase` (WAL, pool,
`writeDurable`, integrity check, checkpoint, incremental vacuum) · migration framework +
`v001_foundation` · `Clock`/`Timestamp`/`DateKey`/`JSONValue`/`Redacted` · `Router` and
`DomainEvent` protocols · design tokens · app shell that launches and creates its store ·
`check-deps` / `check-secrets` / `preflight` / pre-commit hook.

Remaining in M0: `EventJournal` implementation · `UndoCoordinator` + `change_log` replay ·
`BackupService` (create → verify → encrypt → restore) · crash-recovery launch path and the
S20 screen · `OSSignposter` instrumentation · `Tools/crash-harness.sh` ·
`Tools/check-forward-compat.sh`.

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
