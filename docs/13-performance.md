# 13 — Performance Strategy

## 1. Budgets

Budgets are set **before** building, and each is owned by a milestone. A milestone doesn't
close with a red budget.

| # | Metric | Budget | Measured by |
|---|---|---|---|
| P1 | Cold launch → interactive Today | ≤ 400 ms p95 | signpost `launch` |
| P2 | Warm launch | ≤ 150 ms p95 | signpost |
| P3 | Idle resident memory | ≤ 180 MB | `XCTMemoryMetric`, Instruments |
| P4 | Peak memory, active session | ≤ 350 MB | |
| P5 | Peak memory, 500 MB import | ≤ 600 MB | |
| P6 | Main-thread block | never > 8 ms | Time Profiler, hang detection |
| P7 | Scroll / animation | 120 fps, 0 dropped frames | Instruments Animation Hitches |
| P8 | DB read p95 | ≤ 10 ms | signpost on every query |
| P9 | Hybrid search, 200k chunks | ≤ 150 ms p95 | benchmark test |
| P10 | Item → next item transition | ≤ 100 ms | signpost |
| P11 | Local model TTFT | ≤ 800 ms | `ai_call.ttft_ms` |
| P12 | Idle CPU | < 0.5% | Activity Monitor, Instruments |
| P13 | Idle wakeups | 0/sec | Instruments Energy |
| P14 | Disk (excl. blobs) after 1 year | ≤ 250 MB | |
| P15 | Energy impact, 25-min session | "Low" in Activity Monitor | |

P13 deserves emphasis: **zero idle wakeups**. No polling timers anywhere. Due-card counts
update from `ValueObservation`; the next scheduled check is a single `Timer` scheduled for
the next midnight, not a one-second tick.

---

## 2. Launch

400 ms is the whole budget. Allocation:

```
  0–40 ms    process start, framework load (dyld — mostly out of our control)
 40–90 ms    open DB, run PRAGMAs, check migration version   ← no migration on hot path
 90–150 ms   build DI container, restore window state
150–300 ms   Today's first query + first frame
300–400 ms   slack
```

Rules:

- **Nothing heavy in `init`.** The embedding model, the vector file, the job queue, and the
  provider health checks all load lazily after first frame.
- **Migrations don't run at launch if none are pending.** Version check is one integer read.
- **Today's query is one prepared statement** against `daily_rollup` + `idx_card_due`, not a
  computation over `attempt`.
- **The job queue starts 2 seconds after first frame**, at background QoS.
- **Provider health checks are deferred entirely** until AI is first needed.

Measured continuously via `OSSignposter` intervals named per phase, so a regression shows
*which* phase regressed.

---

## 3. Memory

The 180 MB idle budget is tight for a SwiftUI app and is achieved by what's *not* resident:

| Component | Approach |
|---|---|
| Local LLM | **Out of process** (Ollama). This alone is the difference between 180 MB and 5 GB |
| Embedding model | 65 MB, loaded lazily, unloaded after 5 minutes idle |
| Vector matrix | `mmap` — counts as clean, evictable pages, not resident dirty memory |
| SQLite page cache | Capped at 20 MB |
| Rendered markdown | `NSCache` with a 20 MB cost limit, keyed by content hash |
| Chart data | Pre-aggregated rollups; never the raw series |
| Images / PDF pages | Downsampled to display size via `CGImageSourceCreateThumbnailAtIndex` |
| Document text | Never fully resident; chunks fetched per-view |

**The single largest memory decision in this project is running the local model
out-of-process.** Everything else is rounding error by comparison.

---

## 4. Database

| Technique | Detail |
|---|---|
| WAL + `DatabasePool` | Concurrent reads never block on the writer |
| Prepared statement cache | GRDB caches by default; hot queries never re-parse |
| Partial indexes | `WHERE deleted_at IS NULL` — smaller, cache-resident |
| `ValueObservation` off-main | Observations compute on a background queue, deliver diffs on main |
| No N+1 | Repositories return joined aggregates; never a query inside a loop |
| Rollups for analytics | Charts read `daily_rollup`, never aggregate `attempt` live |
| `ANALYZE` after migrations and monthly | Real statistics for the planner |
| Incremental vacuum | 200 pages on quit; never a blocking full `VACUUM` |
| Signpost every query > 5 ms | Slow queries are found in development, not reported by the user |

**Query budget enforcement:** a DEBUG-only assertion fires if any query on the main thread
exceeds 8 ms. It's noisy at first and then it's silent forever, which is exactly what you want
from a guard.

---

## 5. SwiftUI

The five traps that actually cost frames in a SwiftUI app of this shape:

1. **Computing in `body`.** Any formatting, filtering, sorting, or derivation happens in the
   ViewModel and is cached. `body` reads properties. This is the #1 cause of SwiftUI jank and
   the easiest to get wrong.
2. **Over-invalidation.** `@Observable` (not `ObservableObject`) so only views reading a
   changed property invalidate. Large view models are split by update frequency — the session
   timer does not live on the same object as the item content, or every tick redraws the
   question.
3. **Markdown rendering.** Parsing markdown to `AttributedString` on every body evaluation is
   catastrophic on a scrolling list. Pre-parsed once, cached by content hash in an `NSCache`.
4. **Unstable identity.** Every `ForEach` uses a stable `id`. `LazyVStack`/`LazyVGrid`
   everywhere lists can exceed ~50 rows.
5. **View-per-node graphs.** The concept graph (S06) draws in a single `Canvas` pass with a
   pre-computed layout, not 400 `View`s. 400 views is ~15 fps; one `Canvas` is 120 fps.

Additional:

- `.drawingGroup()` only where profiling shows it helps — it costs an offscreen buffer and
  frequently makes things worse.
- `equatable()` on expensive subviews with cheap equality.
- `.task(id:)` for async work tied to identity, so it cancels correctly on change.
- All animations honour Reduce Motion.

---

## 6. Concurrency

- **Everything except UI state is off the main actor.** ViewModels are `@MainActor` but call
  into actors for all work.
- **QoS is explicit**: `.userInitiated` for what the user is waiting on, `.utility` for
  imports, `.background` for provisioning and maintenance.
- **Structured concurrency throughout.** `TaskGroup` for fan-out with bounded width, so an
  import of 200 files doesn't spawn 200 concurrent parsers.
- **Cancellation is honoured everywhere.** `Task.checkCancellation()` in every loop that can
  run longer than 50 ms.
- **No unstructured `Task { }` in views** except where explicitly tied to `.task`.

---

## 7. Charts

`Swift Charts` is fast until it isn't. The cliff is around 2–3k points.

- Hard cap of 2,000 points per series, enforced by `ChartDataPreparer` (`FR-ANL-07`).
- **LTTB downsampling** (Largest-Triangle-Three-Buckets) preserves visual shape far better
  than naive stride sampling — it keeps peaks, which is exactly what you look at on a study
  graph.
- Year heatmaps (365 cells) draw in a single `Canvas`, not 365 views.
- Chart data is prepared in the ViewModel and cached; the chart's `body` only maps values to
  marks.

---

## 8. AI-perceived latency

Raw latency is bounded by the provider. Perceived latency is ours:

| Technique | Effect |
|---|---|
| Stream everything user-facing | First token in < 1.5 s feels instant even at 8 s total |
| Pre-provisioned item pool | Next item is a local read — **zero** network on the hot path |
| Optimistic advance | On free-text submit, advance to the next item; the grade arrives asynchronously |
| Prefetch | While the user reads item N's explanation, item N+1 is already resolved |
| Local-first for short tasks | Classification at T1 is 400 ms vs 2 s round-trip |
| Skeleton states, never spinners | A skeleton with the right shape reads as fast; a spinner reads as broken |
| Cancellation is instant | Cancelling stops the stream and the billing immediately |

**Optimistic advance is the highest-leverage one.** Waiting 3 seconds after every free-text
answer would make sessions feel sluggish; advancing immediately and reconciling the grade
later makes them feel snappy. The grade appears in the recap and, if it changes anything
material, as an inline notice.

---

## 9. Measurement

| Tool | Used for | When |
|---|---|---|
| `OSSignposter` | Launch phases, DB queries, AI calls, embed batches, ingest stages | Always on, near-zero cost |
| Instruments — Time Profiler | Main-thread blocks, hot paths | Per milestone |
| Instruments — Allocations | Leaks, growth over a long session | Per milestone |
| Instruments — Animation Hitches | Dropped frames on scroll and transitions | Per UI milestone |
| Instruments — Energy | Idle wakeups, thermal | Before each release build |
| `XCTMetric` tests | Launch time, memory, DB throughput — with recorded baselines | Every build |
| In-app Diagnostics | Live query timings, job queue, AI latency p50/p95 | Always |

**Baselines are checked into the repo.** A performance test without a baseline is a test that
can't fail, and a performance budget that can't fail isn't a budget.

---

## 10. Known traps and their fixes

Recorded here so they're designed around rather than discovered at month five.

| Trap | Symptom | Fix |
|---|---|---|
| PDFKit accumulation | Memory climbs linearly through a large import | `autoreleasepool` per page — mandatory, not optional |
| `ValueObservation` on main | Stutter on every DB write | Schedule on a background queue, deliver on main |
| Markdown in `body` | Scroll jank on any list of generated content | Pre-parse + `NSCache` by content hash |
| FTS5 after bulk insert | Search degrades badly after a large import | `INSERT INTO chunk_fts(chunk_fts) VALUES('optimize')` post-import |
| Unbounded `TaskGroup` | 200 concurrent parsers, memory spike, thermal throttle | Bounded width (3) |
| SQLite `VACUUM` | Multi-second freeze | `auto_vacuum = INCREMENTAL` + 200 pages on quit |
| WAL growth | `-wal` file grows to hundreds of MB during heavy import | `wal_autocheckpoint = 1000` + explicit checkpoint after bulk work |
| Timer-driven UI | Constant wakeups, battery drain, fans | Event-driven only; one midnight timer for date rollover |
| Chart re-computation | Insights tab feels slow every visit | Prepared once in the ViewModel, cached, invalidated on rollup change |
| Ollama first-token stall | 6-second wait on the first local call after idle | Keep-alive ping every 4 minutes while the app is frontmost |
| `@StateObject` on a large VM | Whole screen redraws on any property change | `@Observable` + split by update frequency |
| Large `NSAttributedString` in code editor | Typing lag on long files | AppKit `NSTextView` with `TextKit 2`, not a SwiftUI `TextEditor` |

---

## 11. Battery and thermal

- Provisioning and re-embedding **only** on AC power or > 50% battery, and never in Low Power
  Mode (`NFR-PLT-04`).
- All background work yields on `ProcessInfo.thermalState >= .fair`.
- ANE is preferred over GPU for embeddings — roughly 4× more power-efficient for this
  workload.
- No background activity at all when the app is not frontmost, except a running session's
  checkpoint heartbeat and an in-flight import the user started.
- Target: a 25-minute session shows **Low** energy impact in Activity Monitor. This is the
  difference between an app you keep open all day and one you quit.
