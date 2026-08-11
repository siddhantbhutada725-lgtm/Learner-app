# 11 — Offline & Synchronisation Architecture

## 1. Two different problems

The brief says "offline synchronisation". That phrase covers two distinct problems with very
different difficulty and value:

| | Problem | Difficulty | Value | Decision |
|---|---|---|---|---|
| **A** | The app works fully offline, and AI work that needs the network resumes automatically when it returns | Moderate | High — this is a daily reality | **Core. Built in M0–M2.** |
| **B** | The same learning data on two Macs (or a Mac and an iPhone), converged | High | Conditional — only if you actually have two machines you learn on | **Deferred. See §6.** |

Everything below §1 is problem A unless stated otherwise. Conflating the two is how projects
like this lose two months.

---

## 2. Local-first by construction

There is no "offline mode" to switch into. The app is **always** offline-first; the network
is an accelerator.

```
                      ┌──────────────────────┐
   every read ───────▶│  SQLite (local)      │◀────── every write
                      └──────────┬───────────┘
                                 │
                     ┌───────────▼────────────┐
                     │  ai_job outbox         │  durable, survives quit/crash
                     └───────────┬────────────┘
                                 │ only when online
                     ┌───────────▼────────────┐
                     │  model providers       │
                     └────────────────────────┘
```

**No feature reads from the network on the critical path.** Item pools, cards, documents,
analytics, and search all resolve from SQLite. The network only fills the pool and improves
explanations.

---

## 3. Capability matrix

| Capability | Offline | Notes |
|---|---|---|
| Review scheduled cards | ✅ Full | FSRS is pure local computation |
| Practise from the item pool | ✅ Full | Pre-provisioned; see §4 |
| Objective grading (MCQ, exact, tests) | ✅ Full | Local; code execution is local anyway |
| Read library, search, annotate | ✅ Full | FTS5 + mmap'd vectors, both local |
| All analytics and charts | ✅ Full | Rollups are local projections |
| Author concepts, cards, items, notes | ✅ Full | |
| Mastery, Elo, bottleneck analysis | ✅ Full | Pure `LearningCore` |
| Session flow, checkpointing, undo | ✅ Full | |
| Tutoring | ⚠️ Degraded | T1 local: shorter, no citations of unembedded docs |
| Free-text grading | ⚠️ Degraded | T1 provisional, re-graded on reconnect, diff shown |
| Mistake classification | ⚠️ Degraded | T1, or heuristic fallback |
| Item generation | ⚠️ Degraded | T1 (badged unverified), else pool only |
| Concept graph / roadmap | ❌ Queued | Stated clearly, not silently deferred |
| Interview mode | ❌ Unavailable | Needs T2 quality to be worth doing |
| Weekly narrative | ❌ Queued | Numbers still shown, prose deferred |

Three rows are the whole reason this matters: reviews, practice, and reading are the bulk of
daily use, and all three are 100% offline.

---

## 4. Pre-provisioning — the Provisioner

The mechanism that makes offline practice work rather than merely degrade.

```
Trigger conditions (ALL must hold):
  · network available
  · app idle > 60 s (no active session)
  · on AC power OR battery > 50%
  · not in Low Power Mode
  · monthly budget below 70% consumed
  · daily provisioning quota not exhausted

Then, at background QoS:
  1. read the next 3 planned days from plan_item
  2. for each (concept, band) compute pool depth vs target (target = 3× expected use)
  3. generate the deficit in batches of 5, lowest-priority jobs
  4. verify newly generated items (§7 of 08-ai-architecture)
  5. stop early on: session start, budget threshold, thermal pressure, or user activity
```

**Cost:** provisioning 3 days ahead is roughly 6 batches ≈ $0.03. Trivial, and it converts
"I'm on a plane so I can't practise" into a non-event.

**Backpressure:** pool depth is capped (never more than 5× expected use) so a long idle
weekend doesn't generate a thousand items nobody will see. Items unused after 60 days are
pruned.

**Thermal and power awareness:** provisioning yields immediately on `ProcessInfo.thermalState
>= .fair` and on Low Power Mode (`NFR-PLT-04`). A background task that heats the machine is a
background task that gets the app quit.

---

## 5. The job outbox

`ai_job` is a durable queue. It is the only path for non-interactive AI work.

```
 queued ──▶ running ──┬──▶ succeeded
    ▲                 ├──▶ failed ──(attempts < max)──▶ queued (backoff)
    │                 │        └────(attempts = max)──▶ dead
    │                 └──▶ deferred (offline / budget)
    └──── network returns / budget resets ────┘
```

**Properties:**

- **Idempotent by design.** Every job carries an `idempotency_key`. Item generation uses
  `hash(concept, band, seed)`; a retry that partially succeeded reuses existing rows instead
  of duplicating (`FR-ITM-10`).
- **Crash-safe.** On launch, jobs stuck in `running` are reset to `queued`. Because jobs are
  idempotent, replaying is safe.
- **Prioritised.** 10 = user is waiting · 30 = session-adjacent · 50 = classification and
  tagging · 80 = provisioning · 95 = re-embedding and maintenance.
- **Bounded concurrency.** Max 3 concurrent cloud jobs, 1 local (local inference is
  serialised — a second concurrent request to an 8B model just makes both slower).
- **Backoff:** 1 s, 2 s, 4 s, 8 s with full jitter; `Retry-After` honoured when present.
- **Dead-letter is visible.** Dead jobs appear in Diagnostics with their error and a retry
  button. Silent permanent failure is the thing this design most wants to avoid.

**Coalescing:** classification and tagging jobs batch up to 20 items per model call while
deferred. A week offline generates one batched call on reconnect, not 140.

---

## 6. Reconnection

```
NWPathMonitor: unsatisfied → satisfied
  └─▶ debounce 3 s (avoid thrash on flaky networks)
  └─▶ health-check configured providers in parallel (2 s timeout each)
  └─▶ router flips to online policy
  └─▶ drain queue in priority order, concurrency-bounded
  └─▶ re-grade provisional grades; if a revised grade differs, surface it:
        "Your answer to Q3 was re-graded 0.7 → 0.9 with a better model.  [See why]"
  └─▶ single summary toast: "Back online. 14 items generated, 2 grades revised."
```

Revised grades are **shown, not silently applied**. A score changing under you without
explanation is worse than a slightly wrong score.

---

## 7. Offline UX rules

1. **State is ambient, never modal.** A small chip in the sidebar. No dialog, ever.
2. **Say what's deferred, not that something failed.** "Roadmap will generate when you're
   back online" — with the job visible in Diagnostics.
3. **Badge degraded output.** Local-model explanations and unverified items carry a marker,
   with a tooltip explaining why.
4. **Never show a spinner for something that isn't coming.** If a capability is queued, say
   queued.
5. **Show the runway.** Today displays "3 days of practice stocked" so an upcoming flight is
   plannable.

---

## 8. Multi-device sync (deferred)

### Why it's deferred

Syncing a SQLite database with an event journal, FSRS state, a vector index, and a blob store
across devices is genuinely hard. The specific hazards:

- **FSRS state is not last-write-wins-safe.** Reviewing card X on the Mac and on the iPhone
  before sync produces two divergent stabilities. Naive LWW silently discards a real review
  and corrupts the scheduling model — the app's most valuable data.
- **The event journal must union, not converge.** Two devices generating events concurrently
  need append-with-dedup semantics, not conflict resolution.
- **Elo and mastery are order-dependent.** Merging two sequences of attempts requires
  recomputing θ from the merged, time-ordered log — not merging the θ values.
- **Blobs and the vector file are large and binary.** They need a separate transport from the
  record sync.
- **Cost:** a correct implementation is 3–5 weeks of work and a permanent source of subtle
  bugs, for a benefit that may be zero if you only learn on one machine.

**This is the single largest complexity risk in the entire brief**, and the honest engineering
answer is to not build it until the need is demonstrated.

### What ships instead (M0)

**Portable, verified, encrypted backups.** Restore on another Mac gives you your data there.
It's manual and it's exclusive-use — but it costs nothing and covers "I got a new Mac" and
"my SSD died", which are the realistic scenarios.

### If it's needed later — the design

Deliberately sketched now so nothing built today forecloses it. **The current schema is
already sync-compatible** — that's why `uuid` columns exist on user-visible entities.

```
Transport:  CloudKit private database via CKSyncEngine
            (free, no server, encrypted, Apple-native)

Model:      record-per-row for domain tables, keyed by uuid

Merge rules — different per table, because one rule can't be right for all:
  concept, skill, card content   → LWW on updated_at, field-level where it matters
  attempt, review, event         → append-only union, dedup by uuid.  Never merged.
  card FSRS state                → NOT synced directly. Recomputed by replaying the
                                   merged `review` log in timestamp order. This is the
                                   key insight: sync the evidence, derive the state.
  concept_mastery, rollups       → not synced at all. Local projections, recomputed
                                   from synced evidence.
  learner_trait                  → merge by evidence union, recompute value
  blobs                          → CKAsset, content-addressed, sync on demand not eagerly
  vectors                        → never synced. Regenerated locally from chunks.

Conflict UI: none for the above. If a genuinely unresolvable conflict occurs
             (same uuid, both edited, different content), keep both and ask.
```

The unifying principle: **sync the immutable evidence, derive everything else locally.** This
is exactly what the event-journal architecture ([03 § 6](03-architecture.md#6-event-journal--the-analytical-backbone))
already makes possible — which is the strongest argument that the architecture is right even
though sync isn't being built.

Estimated cost when needed: 3–4 weeks. Placed at M12+ in the roadmap, gated on the answer to
Open Decision #1.

---

## 9. iCloud Drive (a middle option)

If you want the database on two Macs *without* building record-level sync, storing the
database in iCloud Drive is technically possible and **is not recommended**:

- SQLite over a synced network volume risks lock and WAL corruption.
- Concurrent access from two machines is unsafe.
- Silent conflict copies (`praxis 2.sqlite`) are a genuine data-loss vector.

**Supported middle path instead:** encrypted backups written to an iCloud Drive folder. That
gives off-machine durability and machine-to-machine portability with none of the corruption
risk. It is the recommended configuration and is one toggle in Settings → Backup.
