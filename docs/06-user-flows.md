# 06 — User Flows

Twelve flows cover every primary task. Each states its **entry point**, **success
condition**, **failure/degraded paths**, and **the events written** (which is what makes
analytics possible later).

---

## UF-01 — First launch

```
Launch
  └─▶ No profile → Welcome (single screen, no carousel)
        ├─ "What do you want to get good at?"   [free text]
        ├─ Optional: connect an AI provider     [skip allowed]
        └─▶ Detect local inference
              ├─ Ollama reachable  → "Found Ollama with qwen3:8b. Free tier ready."
              └─ not found         → "No local model. You can add one later." (non-blocking)
        └─▶ Create first skill  ──▶ UF-02
```

**Success:** user is in a diagnostic within 90 seconds of first launch.

**Degraded:** with no provider configured at all, the app still creates the skill and lets
you author concepts and cards manually. It says so plainly rather than blocking:
*"Without a model I can't generate a roadmap. You can add concepts yourself, or add a key
in Settings."*

**Design note:** there is no multi-step onboarding tour. The first meaningful action is the
onboarding.

**Events:** `profile_created`, `provider_configured`, `skill_created`.

---

## UF-02 — Add a skill and get placed

This is the flow that determines whether the app is trusted. It has to feel like a competent
person assessing you, not a form.

```
[+ Add skill]
  └─▶ "What do you want to learn?"           free text, e.g. "Swift concurrency"
        └─▶ AI clarifies scope (1 turn, ≤3 questions, all skippable)
              "Are you aiming at: shipping production async code / interview depth /
               understanding the runtime? And do you have a deadline?"
        └─▶ Generate concept DAG                        [best free T2 model · ~20 s · streamed]
              ├─ validate acyclic  ─── cycles found ──▶ break lowest-weight edge, report
              ├─ dedupe against existing skills' concepts
              └─▶ Show proposed graph  ──▶ user may edit / merge / delete before accepting
        └─▶ Diagnostic  ──▶ UF-03
        └─▶ Placement result  (tested vs inferred, clearly separated)
        └─▶ Roadmap generation                          [T2 · ~15 s · falls back to T0 ordering]
        └─▶ Skill Overview
```

**Failure paths:**

| Failure | Response |
|---|---|
| No network, no local model | Offer 12 built-in seed graphs; or author manually |
| DAG generation returns invalid JSON | One repair pass → escalate tier → manual authoring with an apology and the raw output preserved |
| Generated graph is obviously wrong | User edits before accepting. Nothing is persisted until accepted. Rejections are logged as generation-quality signal |
| Duplicate of an existing skill | Detected by name + concept overlap ≥ 60%; offers merge |

**Events:** `skill_created`, `graph_generated`, `graph_edited`, `diagnostic_started`.

---

## UF-03 — Adaptive diagnostic

```
Start (θ = 1200 prior, se = 400)
  │
  ├─▶ select item maximising information near current θ
  │     (prefer verified items; generate on demand if pool is thin)
  ├─▶ present · capture answer + latency + confidence
  ├─▶ update θ, se via Elo
  │
  ├── se > threshold AND items < 25 AND minutes < 12 ──▶ loop
  │
  └─▶ terminate
        ├─ propagate θ to unprobed concepts via prerequisite DAG (flagged low-confidence)
        ├─ write concept_mastery rows with evidence_n
        └─▶ Placement result screen  →  user may override any concept
```

**Termination is capped in three dimensions** (precision, item count, wall-clock) because a
diagnostic that runs long is a diagnostic that gets abandoned, and an abandoned diagnostic
produces worse placement than a short one.

**"I don't know"** sets `S = 0` for θ but is recorded distinctly (`response_json.idk = true`)
so that "didn't know" and "got it wrong" stay separable forever. Only the latter creates a
`mistake` row.

**Degraded:** offline with a thin item pool → shorter diagnostic over available items, with
the placement explicitly labelled provisional and a prompt to re-run when online.

**Events:** `diagnostic_started`, `item_attempted` ×n, `diagnostic_completed`,
`placement_overridden`.

---

## UF-04 — Daily session (the core loop)

```
Today  ──[Start]──▶  SessionService.begin(skill, minutes)
  │
  ├─▶ PLAN the session (pure, local, <5 ms)
  │     ├─ due reviews (FSRS, capped)
  │     ├─ bottleneck concepts (high downstream-unlock × low mastery)
  │     ├─ interleave partners (≥3 concepts → shuffle)
  │     └─ target mix: 40% review · 40% practice · 20% new
  │
  ├─▶ CHECK item pool per (concept, band)
  │     ├─ sufficient  ──▶ proceed immediately
  │     └─ thin        ──▶ enqueue generation (background, non-blocking)
  │                        proceed with what exists
  │
  ├─▶ SEGMENT LOOP
  │     learn → example → practice → quiz → code → recap
  │     │
  │     ├─ present item
  │     ├─ answer  ──▶ attempt row (synchronous=FULL, immediate)
  │     ├─ grade   ──┬─ objective  → local, instant
  │     │            └─ free text  → AI, streamed; item advances optimistically
  │     ├─ update Elo(item), θ(concept), FSRS(linked cards)
  │     ├─ incorrect → mistake row + classification job (deferrable)
  │     ├─ checkpoint (every transition + 10 s heartbeat)
  │     └─ adapt difficulty (3 correct → up · 2 wrong → down)
  │
  └─▶ RECAP  ──▶ rollup update, card approval queue, next-session suggestion
```

**Interruption is a first-class path, not an error:**

| Interruption | Behaviour |
|---|---|
| ⌘W / ⌘Q | Session → `paused`. Resumable from Today for 24 h |
| Crash / `kill -9` | Checkpoint replayed at launch; at most 10 s and the current keystrokes lost |
| Sleep / lid close | Focus timer stops; elapsed continues; no state change |
| Loses focus > 30 s | Focus accounting pauses (`FR-SES-05`) |
| Idle > 10 min in-session | Soft prompt: "Still here?" → auto-pause at 20 min |
| 24 h elapsed while paused | Auto-closed as `expired` with partial credit; work is never lost |

**Events:** `session_started`, `segment_started`, `item_attempted`, `mistake_logged`,
`card_created`, `session_paused`, `session_resumed`, `session_ended`.

---

## UF-05 — Review

```
Today / Review ──▶ build queue
  ├─ due cards ordered by (overdue-ness, then interleave by concept)
  ├─ cap at daily maximum
  └─ if backlog > cap: show the honest message, spread the rest
  │
  └─▶ per card:  show front → reveal → rate (1–4) → FSRS update → review row (FULL)
        └─ rating = Again 3× in a session   ──▶ card flagged for re-teaching, dropped from queue
        └─ lapses ≥ 8                       ──▶ leech: suspended, routed to a learn segment
  │
  └─▶ Summary: n done · accuracy · next due · tomorrow's forecast
```

**Fully offline.** Reviews never require a model — this is why the app remains genuinely
useful with zero AI configured.

**Events:** `review_started`, `card_reviewed`, `card_leeched`, `review_completed`.

---

## UF-06 — A mistake becomes a lesson

The chain from error to durable improvement. This is the app's differentiating flow.

```
Incorrect attempt
  └─▶ mistake row created immediately (category from a fast local heuristic)
  └─▶ classification job enqueued  [T1 local · deferrable · batched]
        └─▶ category + subtype + why + fix
  └─▶ embed the mistake summary  [T0 on-device]
  └─▶ cluster
        ├─ cosine ≥ 0.82 to an existing pattern centroid AND same category
        │     └─▶ attach · occurrences++ · recompute trend if n ≥ 5
        └─ else → hold in "unclustered"; re-cluster nightly at n ≥ 3
  │
  └─▶ if pattern occurrences crosses 5 OR trend turns "worsening"
        └─▶ surface on Today  ──▶ [Drill]
              └─▶ drill session: 6–10 items targeting that pattern specifically
                    └─▶ outcome updates the trend
  │
  └─▶ if pattern is conceptual and drilling hasn't helped in 2 attempts
        └─▶ escalate to a re-teach segment (explanation, not repetition)
```

**The escalation rule matters.** Drilling a conceptual misunderstanding just practises the
misunderstanding. After two failed drills the system stops drilling and re-teaches. This is
encoded in `RemediationPolicy` in `LearningCore` as a pure function — testable, inspectable,
not a prompt.

**Events:** `mistake_logged`, `mistake_classified`, `pattern_formed`, `pattern_trend_changed`,
`drill_started`, `remediation_escalated`.

---

## UF-07 — Import documents

```
Drag & drop / ⌘O / Finder Services
  └─▶ per file (bounded concurrency = 3):
        ├─ sha256 → already imported? ──▶ link, don't duplicate
        ├─ UTType detect → parser
        ├─ EXTRACT   (PDFKit / XML / Vision OCR / text)
        │     └─ fail → mark `failed` with a reason; batch continues
        ├─ NORMALISE → Markdown + block structure
        ├─ CHUNK     (structure-aware, 512–1024 tok, 15% overlap)
        ├─ EMBED     (Core ML, batches of 32, ANE)
        ├─ INDEX     (FTS5 + vector file append)
        ├─ TAG       (concept linking) [T1 · deferrable · batched]
        └─ SUMMARISE (document-level)  [T1/T2 · deferrable]
  └─▶ Library, with per-file state and a retry affordance on failures
```

Progress is per-file and per-stage. A 340-page PDF shows *"extracting 12/340"*, not an
indeterminate spinner. Import is fully resumable — the pipeline stage is persisted, so quit
and relaunch continues where it stopped.

**ZIP handling:** expanded into a quarantine directory with hard limits (10k entries,
100:1 compression ratio, 8 levels deep, 2 GB total, no absolute or `..` paths). Violations
abort that archive with a specific message.

**Events:** `document_imported`, `document_failed`, `chunks_indexed`, `document_tagged`.

---

## UF-08 — Grounded tutoring

```
Question (Chat, or "Explain more" in a session)
  │
  ├─▶ ASSEMBLE CONTEXT (budgeted, in priority order)
  │     1. system + pedagogy policy         ~600 tok
  │     2. learner model card (top traits)  ~300 tok
  │     3. concept + mastery state          ~200 tok
  │     4. recent mistakes on this concept  ~200 tok
  │     5. retrieved chunks (hybrid, top-k, reranked)   ~1500 tok
  │     6. conversation tail                ~1000 tok
  │
  ├─▶ ROUTE   (T2 default; local fallback when quota is exhausted)
  ├─▶ STREAM  (first token < 800 ms local / < 1.5 s cloud)
  ├─▶ CITE    (chunk ids → clickable source references)
  │
  └─▶ AFTERWARDS
        ├─ offer: make a card · quiz me · add concept · "too abstract"
        └─ "too abstract" / "explain differently" → learner-trait evidence, not just a retry
```

**Degraded ladder:** T2 → T1 (local, shorter, no citations) → T0 (retrieval only:
*"I can't generate an explanation offline, but here are the 3 most relevant passages from
your library"*). The last rung is genuinely useful, which is the point.

**Events:** `chat_turn`, `retrieval_performed`, `citation_opened`, `explanation_rejected`.

---

## UF-09 — Weekly review

```
Sunday 18:00 (local, configurable) — only if ≥3 sessions that week
  └─▶ compute the week strictly from rollups + events   [no AI yet]
  └─▶ AI writes the narrative from that computed summary only  [T2, structured input]
  └─▶ notification: "Your week is ready"
  └─▶ Insights › This week
        ├─ what moved · what didn't · what you avoided
        ├─ one thing to stop
        ├─ ≤3 concrete next actions, each a button
        └─ [This is wrong] ──▶ feedback recorded as generation-quality signal
```

**The AI never computes the numbers.** It receives a computed JSON summary and writes prose.
This eliminates an entire class of failure where a model confidently states an arithmetic
result that contradicts the chart directly above it.

**Events:** `weekly_review_generated`, `weekly_review_opened`, `weekly_action_taken`.

---

## UF-10 — Offline day

```
Network lost (NWPathMonitor)
  └─▶ router flips to offline policy within 2 s; sidebar shows a subtle offline chip
  │
  ├─ FULLY AVAILABLE     reviews · practice from pool · reading · search ·
  │                      notes · analytics · manual authoring · local-model chat
  ├─ DEGRADED            tutoring → local model, no citations of un-embedded docs
  │                      grading → local rubric model, marked "provisional, will re-grade"
  ├─ QUEUED              item generation · roadmap · weekly review · classification
  └─ BLOCKED             nothing that the user can initiate silently fails
  │
  └─▶ Network returns
        ├─ drain queue by priority; provisional grades re-graded and diffs surfaced
        └─ toast: "Back online. 14 items generated, 2 grades revised."
```

**Pre-provisioning** (`FR-OFF-02`) is what makes this work: while online, idle, and on AC
power, the app generates items for the next 3 planned days. A flight is a normal day.

**Events:** `network_changed`, `job_deferred`, `job_drained`, `grade_revised`.

---

## UF-11 — Undo

```
Destructive action (delete concept / card / document / reject item / clear pattern)
  └─▶ within one transaction:
        ├─ set deleted_at (soft delete — nothing is actually removed)
        └─ write change_log rows under a single group_uuid
  └─▶ inline toast: "Deleted 'Heaps' and 6 cards.  [Undo ⌘Z]"
  │
  ⌘Z  └─▶ replay the group's inverse operations in reverse order, one transaction
  ⇧⌘Z └─▶ redo, until a new action supersedes the stack
  │
  └─▶ History (Settings › Diagnostics) lists the last 200 groups, each individually undoable
  └─▶ purge job removes soft-deleted rows older than 30 days (configurable, can be off)
```

**Two tiers** because they solve different problems: `UndoManager` handles text editing
within a field (free, native, expected). The `change_log` handles data operations and
survives relaunch — which `UndoManager` does not. Both are bound to ⌘Z; the responder chain
resolves which applies.

**Events:** `action_undone`, `action_redone`.

---

## UF-12 — Backup, restore, migrate

```
BACKUP  (hourly / daily / weekly / manual / pre-migration)
  └─▶ SQLite online backup API → temp file
  └─▶ verify: open copy, PRAGMA integrity_check, count key tables
  └─▶ encrypt (ChaCha20-Poly1305, key from Keychain)
  └─▶ move into place atomically · record in backup_record · prune by retention

RESTORE
  └─▶ pick a backup (list shows date, size, schema version, verified ✓)
  └─▶ decrypt → verify → **backup the current DB first** → atomic swap → relaunch

EXPORT  (portable, documented, no lock-in)
  └─▶ praxis-export-YYYYMMDD/
        ├─ praxis.sqlite        full database
        ├─ manifest.json        schema version, counts, app version, checksum
        ├─ blobs/               original files, content-addressed
        └─ README.md            schema documentation, so the export is useful without the app

LAUNCH-TIME CORRUPTION
  └─▶ integrity_check fails ──▶ Recovery screen, newest verified backup offered,
                                current DB preserved as praxis.corrupt.<ts>.sqlite
```

Nothing is ever deleted during restore. The corrupt database is kept; the pre-restore
database is kept. Disk is cheap and a bad restore is unrecoverable.

**Events:** `backup_created`, `backup_verified`, `restore_performed`, `corruption_detected`.

---

## Cross-cutting interaction rules

Applied to every flow above.

1. **Never block on the network.** Any flow that would wait > 300 ms on a remote call
   proceeds optimistically or offers a degraded path.
2. **Never lose typed text.** Draft answers, notes, and chat inputs are checkpointed every
   5 seconds and restored on relaunch.
3. **Every destructive action is undoable and says so in the same toast.**
4. **Every AI-originated claim is attributable.** Model, prompt version, and cost are one
   click away on every generated artefact.
5. **Every long operation is cancellable, and cancelling stops the spend.**
6. **Confirmation dialogs are used only where undo is impossible.** There are exactly three:
   restore-from-backup, purge soft-deleted data, and delete-all-data.
