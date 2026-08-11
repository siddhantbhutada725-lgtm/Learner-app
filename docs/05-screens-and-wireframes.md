# 05 — Screen Designs & Wireframes

## 1. Navigation model

A standard macOS three-column `NavigationSplitView`, collapsing to two where a third column
would be empty. Sidebar is persistent; detail column adapts.

```
┌────────────┬───────────────────────┬────────────────────────────┐
│  SIDEBAR   │  CONTENT (list/grid)  │  DETAIL (inspector/canvas) │
│  180–260px │  flexible, min 320px  │  flexible, min 420px       │
└────────────┴───────────────────────┴────────────────────────────┘
```

**Session mode is the exception**: it takes over the whole window (sidebar hidden, single
column, distraction-free). This is deliberate — the session is the only place where the app
should feel like an app you're *inside*, not one you're *browsing*.

### Sidebar

```
┌──────────────────────────┐
│  ⌘K  Search…             │   ← command palette entry
├──────────────────────────┤
│  ◉  Today            12  │   ← default; badge = due + planned
│  ⚡ Session              │
│  ↺  Review           37  │
│  ⚠  Mistakes          4  │
├──────────────────────────┤
│  SKILLS                  │
│   ▸ DSA            ●73%  │
│   ▸ Swift Concur.  ●41%  │
│   ▸ Linear Algebra ●18%  │
│   +  Add skill           │
├──────────────────────────┤
│  ▤  Library              │
│  ◈  Insights             │
│  ✳  Chat                 │
├──────────────────────────┤
│  ⚙  Settings             │
│  ▲ Gemini 71% · local ∞ │   ← always-visible quota meter
└──────────────────────────┘
```

The quota meter is pinned at the bottom permanently. Under a zero-spend configuration the
thing that runs out is free-tier requests, not money — and a limit you cannot see is a limit
that surprises you mid-session.

## 2. Screen inventory

| # | Screen | Pillar | Priority |
|---|---|---|---|
| S01 | Today | P2 | P0 |
| S02 | Session (Learn / Practice / Quiz / Code / Recap) | P2 | P0 |
| S03 | Skill Overview | P1 | P0 |
| S04 | Concept Detail | P1 | P0 |
| S05 | Diagnostic | P1 | P0 |
| S06 | Concept Graph | P1 | P1 |
| S07 | Review | P3 | P0 |
| S08 | Mistakes | P4 | P0 |
| S09 | Mistake Pattern Detail | P4 | P1 |
| S10 | Insights / Analytics | P5 | P1 |
| S11 | Learner Model | P5 | P1 |
| S12 | Library (documents) | — | P1 |
| S13 | Document Reader | — | P1 |
| S14 | Chat | — | P0 |
| S15 | Plan (30-day) | P2 | P1 |
| S16 | Interview Mode | P2 | P1 |
| S17 | Settings (7 panes) | — | P0 |
| S18 | Command Palette | — | P1 |
| S19 | Onboarding / New Skill | P1 | P0 |
| S20 | Diagnostics & Recovery | — | P0 |

---

## S01 — Today

**The single most important screen.** It answers one question — *what do I do right now* —
and it must answer it in under two seconds with a single obvious action.

```
┌───────────────────────────────────────────────────────────────────────────┐
│  Tuesday, 11 August                              🔥 14-day streak          │
│                                                                            │
│  ┌──────────────────────────────────────────────────────────────────────┐ │
│  │                                                                       │ │
│  │   ▶  Start today's session                              25 min       │ │
│  │      DSA · Graph traversal + 12 reviews                              │ │
│  │      ─────────────────────────────────────────────                   │ │
│  │      Why this: BFS is blocking 4 downstream concepts,                │ │
│  │      and 12 cards are due today.                        ⓘ            │ │
│  │                                                                       │ │
│  └──────────────────────────────────────────────────────────────────────┘ │
│                                                                            │
│  ALSO WORTH DOING                                                          │
│  ┌───────────────────┬───────────────────┬─────────────────────────────┐  │
│  │ ↺ 37 reviews due  │ ⚠ Drill a pattern │ ◈ Weekly review ready       │  │
│  │   ~14 min         │   "off-by-one"    │   Sun's data is in           │  │
│  │   [Review]        │   ×9 · worsening  │   [Read]                     │  │
│  └───────────────────┴───────────────────┴─────────────────────────────┘  │
│                                                                            │
│  ONE THING TO STOP                                                         │
│  ┌──────────────────────────────────────────────────────────────────────┐ │
│  │  You've spent 3h 20m re-reading sorting notes this week and your      │ │
│  │  accuracy there is already 94%. That time is better spent on graphs.  │ │
│  │                                        [Show evidence]  [Disagree]    │ │
│  └──────────────────────────────────────────────────────────────────────┘ │
│                                                                            │
│  THIS WEEK          ▓▓▓▓▓░░  4 / 5 sessions      2h 40m / 5h focus         │
│  ▁▃▅▂▇▁▁  Mon Tue Wed Thu Fri Sat Sun                                      │
└───────────────────────────────────────────────────────────────────────────┘
```

**Design decisions:**

- **One primary action, enormous.** Everything else is secondary. The failure mode of
  learning apps is a dashboard that makes you choose; choosing is friction and friction is
  where habits die.
- **"Why this" is always present and always clickable.** Principle 3. Clicking opens the
  evidence: which concepts, which downstream dependencies, which cards.
- **"One thing to stop"** is a first-class element, not buried. It's the highest-value and
  rarest thing an AI tutor can offer, and the brief asked for it explicitly. It always ships
  with `[Show evidence]` and `[Disagree]` — disagreement is recorded as a learner-model
  signal.
- **No numbers without context.** "4/5 sessions" not "80% complete".

**States:** *first-run* (no skills → single "Add your first skill" card) · *all done*
(celebratory, offers optional extra practice, does **not** manufacture work) · *offline*
(banner: "Offline — using pre-generated items, 3 days stocked") · *budget exceeded*
(banner: "Free-tier quota used up — local models until 00:00").

---

## S02 — Session

Full-window takeover. Chrome reduced to a thin progress rail and an exit affordance.

### S02a — Learn segment

```
┌───────────────────────────────────────────────────────────────────────────┐
│ ✕   DSA › Graph traversal          ▓▓▓▓▓▓░░░░░░░░  6/14      ⏱ 08:12      │
├───────────────────────────────────────────────────────────────────────────┤
│                                                                            │
│    Breadth-first search                                                    │
│                                                                            │
│    BFS explores a graph in layers. You keep a queue of nodes at the        │
│    current frontier, and you never move to depth d+1 until every node      │
│    at depth d has been seen.                                               │
│                                                                            │
│    ┌────────────────────────────────────────────────────────┐             │
│    │   (a)──(b)──(d)          frontier: [a] → [b,c] → [d]   │             │
│    │    │                                                    │             │
│    │   (c)                                                   │             │
│    └────────────────────────────────────────────────────────┘             │
│                                                                            │
│    The key property: the first time you reach a node, you have             │
│    reached it by a shortest path (in edge count). That single fact         │
│    is why BFS solves shortest-path on unweighted graphs and DFS            │
│    does not.                                                               │
│                                                                            │
│    ▸ From your library: "CLRS §22.2" — p. 594          [Open]              │
│                                                                            │
│  ┌──────────────────────────────────────────────────────────────────────┐ │
│  │ Confusing?  [Explain differently] [Analogy] [Show code] [Slower]     │ │
│  └──────────────────────────────────────────────────────────────────────┘ │
│                                                                            │
│                                             [I've got it  →]  ⏎           │
└───────────────────────────────────────────────────────────────────────────┘
```

The adaptation controls are **always visible, never AI-initiated**. The brief asks the AI to
"notice confusion and respond" — the honest version of that is to make the response one
keystroke away and *also* offer it proactively when signals fire. Detecting confusion is
unreliable; making the fix free is not.

### S02b — Practice / quiz segment

```
┌───────────────────────────────────────────────────────────────────────────┐
│ ✕   DSA › Graph traversal          ▓▓▓▓▓▓▓▓░░░░░░  8/14      ⏱ 11:40      │
├───────────────────────────────────────────────────────────────────────────┤
│  Question 3 of 6                              medium · ✓ verified          │
│                                                                            │
│  You run BFS from node A on an unweighted graph and record dist[].         │
│  You then add one edge (A,Z) with weight 1. Which nodes' dist values       │
│  can decrease?                                                             │
│                                                                            │
│   ○ A  Only Z                                                              │
│   ○ B  Z and every node whose current distance exceeds dist[Z]+1           │
│   ○ C  All nodes                                                           │
│   ○ D  None — BFS results are stable under edge addition                   │
│                                                                            │
│  ─────────────────────────────────────────────────────────────────────    │
│  How sure are you?   ①  ②  ③  ④  ⑤        (optional · press 1–5)          │
│                                                                            │
│                                        [Hint]           [Submit  ⏎]        │
└───────────────────────────────────────────────────────────────────────────┘
```

After submission, feedback replaces the options in place — never a modal, never a screen
change:

```
│  ✓ Correct — B                                            +18 θ  ↑1247    │
│                                                                            │
│  Right. Adding (A,Z) can only shorten paths that route through Z, so       │
│  any node currently farther than dist[Z]+1 may improve.                    │
│                                                                            │
│  Why D is tempting: BFS *is* stable under edge *removal* from a tree,      │
│  which is probably the property you were reaching for.                     │
│                                                                            │
│  📌 Card created: "Effect of edge addition on BFS distances"   [Edit]      │
│                                                        [Next  ⏎]           │
```

And on an incorrect answer, the mistake capture is inline and one keystroke to accept:

```
│  ✗ You chose C — the answer is B                          −11 θ  ↓1218    │
│                                                                            │
│  ⚠  Logged as: conceptual → over-generalisation                            │
│     "Assumed a local change propagates globally."                          │
│     This is the 3rd time this month.        [Correct classification ⌥]     │
│                                                                            │
│                                    [Explain more]      [Next  ⏎]           │
```

### S02c — Code segment

```
┌───────────────────────────────────────────────────────────────────────────┐
│ ✕   DSA › Graph traversal          ▓▓▓▓▓▓▓▓▓▓░░░░  11/14     ⏱ 18:03      │
├──────────────────────────────────┬────────────────────────────────────────┤
│ Implement BFS returning the      │  1  func bfs(_ g: [[Int]],             │
│ shortest-path distance from      │  2           from s: Int) -> [Int] {   │
│ `s` to every node. Unreachable   │  3      var dist = Array(repeating:    │
│ nodes get −1.                    │  4          -1, count: g.count)        │
│                                  │  5      ▏                              │
│ Constraints                      │  6                                     │
│  • 1 ≤ n ≤ 10⁵                  │  7  }                                   │
│  • adjacency list                │                                        │
│                                  │                                        │
│ ─────────────────────────────    ├────────────────────────────────────────┤
│ Tests                            │  ▶ Run (⌘R)          ⚠ sandboxed        │
│  ✓ single node                   │                                        │
│  ✓ line graph                    │  ✗ disconnected — expected [0,1,-1]    │
│  ✗ disconnected                  │    got [0,1,0]                         │
│  · large (hidden)                │                                        │
│                                  │  Your unreachable default is being     │
│                                  │  overwritten. Look at line 3 vs the    │
│                                  │  loop guard.                           │
│                                  │                          [Hint 2 of 3] │
└──────────────────────────────────┴────────────────────────────────────────┘
```

Hints are **staged and counted** — each one reduces the attempt's credit weight
(`S × 0.6^hints`), which is shown before you take it. Free hints destroy the signal that
makes adaptive difficulty work.

### S02d — Recap

```
┌───────────────────────────────────────────────────────────────────────────┐
│  Session complete · 24 min focused · DSA › Graph traversal                 │
│                                                                            │
│    14 items      11 correct (79%)      ✓ in the target band                │
│    θ 1198 → 1247 (+49)                 4 cards created                     │
│                                                                            │
│  WHAT MOVED                                                                │
│    BFS traversal      ▓▓▓▓▓▓▓░░  71 → 78                                   │
│    Queue invariants   ▓▓▓▓░░░░░  38 → 46                                    │
│    Shortest paths     ▓▓░░░░░░░  15 → 19   ← still weak, scheduled Thu     │
│                                                                            │
│  ONE MISTAKE WORTH REMEMBERING                                             │
│    You over-generalised a local graph change to a global one (3rd time).   │
│    Next time: ask "what's the smallest set this could affect?"             │
│                                                        [Drill this now]    │
│                                                                            │
│  NEXT                                                                      │
│    Tomorrow: 18 reviews + Dijkstra intro (~22 min)                          │
│                                                                            │
│                            [Done  ⏎]        [One more round]               │
└───────────────────────────────────────────────────────────────────────────┘
```

**Exactly one mistake is surfaced**, not all of them. A recap listing eight failures is a
recap nobody reads. The rest are in Mistakes when you want them.

---

## S03 — Skill Overview

```
┌───────────────────────────────────────────────────────────────────────────┐
│  DSA                                            [Study] [Plan] [Graph] ⋯   │
│  Goal: pass FAANG-level interviews · target 15 Nov 2026                    │
├───────────────────────────────────────────────────────────────────────────┤
│   Mastery 73%     ●●●●●●●○○○      42 of 58 concepts ≥ 70                   │
│   ▓▓▓▓▓▓▓░░░  θ 1247 ±86 · retention 88% · 31h focused · last: today       │
├───────────────────────────────────────────────────────────────────────────┤
│  WEAKEST                              STRONGEST                            │
│   Shortest paths        19  ⚠         Arrays & strings         96          │
│   Dynamic programming   24  ⚠         Hash maps                94          │
│   Graph traversal       78            Sorting                  91          │
│                                                                            │
│  BOTTLENECK                                                                │
│   ┌─────────────────────────────────────────────────────────────────────┐ │
│   │  "Shortest paths" is gating 7 downstream concepts, including all of │ │
│   │  Dijkstra, A*, Bellman-Ford, and 3 DP-on-graphs topics.             │ │
│   │  Estimated 2.5h to unblock.                     [Make this the plan]│ │
│   └─────────────────────────────────────────────────────────────────────┘ │
│                                                                            │
│  CONCEPTS                              ▾ by depth   ▾ all   🔍 filter      │
│  ┌────────────────────────────────────────────────────────────────────┐   │
│  │ ▸ Foundations            8 concepts   ▓▓▓▓▓▓▓▓▓░  93%              │   │
│  │ ▸ Trees                 11 concepts   ▓▓▓▓▓▓▓░░░  74%              │   │
│  │ ▾ Graphs                14 concepts   ▓▓▓▓░░░░░░  41%              │   │
│  │     Representations              ▓▓▓▓▓▓▓▓▓░  88   ✓ 4 cards       │   │
│  │     BFS                          ▓▓▓▓▓▓▓░░░  78   ✓ 6 cards       │   │
│  │     DFS                          ▓▓▓▓▓▓░░░░  69   ✓ 5 cards       │   │
│  │     Topological sort             ▓▓▓░░░░░░░  31   · 1 card        │   │
│  │     Shortest paths (unweighted)  ▓▓░░░░░░░░  19   ⚠ blocking 7    │   │
│  │     Dijkstra                     ░░░░░░░░░░   0   🔒 locked       │   │
│  └────────────────────────────────────────────────────────────────────┘   │
└───────────────────────────────────────────────────────────────────────────┘
```

`🔒 locked` = prerequisites unmet. Hovering shows which. The lock is advisory — you can
always study anything, but the app tells you it thinks you'll bounce.

---

## S04 — Concept Detail

```
┌───────────────────────────────────────────────────────────────────────────┐
│  ← Graphs                                                                  │
│  Shortest paths (unweighted)                        [Study] [Add card] ⋯   │
├───────────────────────────────────────────────────────────────────────────┤
│  MASTERY 19 / 100                                          low confidence  │
│  ┌──────────────────────────────────────────────────────────────────────┐ │
│  │ Ability  θ 1043 ±180  ▓▓░░░░░░  0.24  ×0.45     from 6 attempts     │ │
│  │ Retention           ▓░░░░░░░░  0.11  ×0.30     1 card, due today    │ │
│  │ Coverage            ▓▓▓░░░░░░  0.33  ×0.15     2 of 6 subtopics     │ │
│  │ Recency             ▓▓▓▓▓▓░░░  0.62  ×0.10     last seen 12d ago    │ │
│  └──────────────────────────────────────────────────────────────────────┘ │
│  ⓘ Only 6 attempts — treat this number as a rough estimate.                │
│                                                                            │
│  PREREQUISITES        ✓ BFS 78   ✓ Graph representations 88                │
│  UNLOCKS              Dijkstra · Bellman-Ford · A* · DP on DAGs (+3)       │
│                                                                            │
│  YOUR HISTORY                                                              │
│    ●───○───●───○───○───●            6 attempts · 50% · avg 94s             │
│    12 Jul        11 Aug                                                    │
│                                                                            │
│  MISTAKES HERE (3)                                                         │
│    conceptual  Confused BFS-layer distance with edge-weight sum   ×2       │
│    careless    Forgot to initialise unreachable to −1              ×1      │
│                                                                            │
│  FROM YOUR LIBRARY                                                         │
│    CLRS §22.2 p.594 · "Graph Algorithms.pdf" p.12 · your note 3 Aug        │
│                                                                            │
│  CARDS (1)     ▸ "Why does BFS give shortest paths?"      due today        │
└───────────────────────────────────────────────────────────────────────────┘
```

This screen is the concrete embodiment of Principle 3: the mastery number is fully
decomposed, the sample size is stated, and every input is a link.

---

## S05 — Diagnostic

```
┌───────────────────────────────────────────────────────────────────────────┐
│  Placing you in: Swift Concurrency                          ✕ skip         │
│  ▓▓▓▓▓▓▓▓░░░░░░░░  question 8 · roughly 4 more                            │
├───────────────────────────────────────────────────────────────────────────┤
│                                                                            │
│   You have an actor with a method that awaits a network call and then      │
│   mutates its own state. Between the await and the mutation, can another   │
│   task have entered the actor?                                             │
│                                                                            │
│    ○  No — actors serialise all access                                     │
│    ○  Yes — await is a suspension point and reentrancy is allowed          │
│    ○  Only if the actor is @MainActor                                      │
│    ○  I don't know                          ← always present, never penalised │
│                                                                            │
│   ─────────────────────────────────────────────────────────────           │
│   Confidence  ①②③④⑤                                     [Next ⏎]           │
│                                                                            │
│   ⓘ  This adapts as you go. Wrong answers are useful — they're             │
│      how it finds your edge faster.                                        │
└───────────────────────────────────────────────────────────────────────────┘
```

**"I don't know" is a first-class, unpenalised option.** It carries different information
than a wrong guess — it separates absent knowledge from mistaken knowledge, which is the
whole point of a diagnostic. Guessing pollutes the estimate.

Result screen:

```
┌───────────────────────────────────────────────────────────────────────────┐
│  Here's where I think you are                                              │
│                                                                            │
│   Overall: intermediate     θ 1310    from 11 items in 6 min               │
│                                                                            │
│   You clearly know          You're shaky on         You haven't met        │
│    async/await basics        actor reentrancy        Sendable checking     │
│    Task groups               isolation domains       distributed actors    │
│    MainActor basics          @preconcurrency         custom executors      │
│                                                                            │
│   What I inferred without testing (lower confidence):                      │
│    · structured cancellation — assumed weak, because it depends on         │
│      task groups where you were slow but correct                           │
│                                        [Test that too]  [Sounds right]     │
│                                                                            │
│   Proposed starting point:  Actor isolation & reentrancy                   │
│                                                                            │
│                       [Adjust anything ▾]        [Build my roadmap →]      │
└───────────────────────────────────────────────────────────────────────────┘
```

Note the explicit separation of **tested** from **inferred**. Propagated estimates through
the prerequisite DAG are useful but must be labelled as guesses (`FR-DIA-05`).

---

## S06 — Concept Graph

```
┌───────────────────────────────────────────────────────────────────────────┐
│  DSA › Graph                    ▾ mastery  ▾ all depths   ⌕      ⊞ ⊟ ⤢    │
├───────────────────────────────────────────────────────────────────────────┤
│                                                                            │
│      ●Arrays ──────► ●Hash maps ──────► ●Sets                             │
│         │                 │                                                │
│         ▼                 ▼                                                │
│      ●Sorting ──────► ◐Binary search                                       │
│         │                 │                                                │
│         ▼                 ▼                                                │
│      ◐Trees ────────► ◐BST ──────► ○Balanced trees                        │
│         │                                                                  │
│         ▼                                                                  │
│      ◐Graph repr ───► ◐BFS ──┬──► ◑Shortest paths ──► ○Dijkstra           │
│                       ◐DFS ──┘         ▲                    │              │
│                         │              │                    ▼              │
│                         ▼          ⚠ BOTTLENECK        ○Bellman-Ford      │
│                      ◑Topo sort                                            │
│                                                                            │
│   ● ≥80   ◐ 40–79   ◑ 1–39   ○ untouched   🔒 locked                       │
└───────────────────────────────────────────────────────────────────────────┘
```

Rendered with SwiftUI `Canvas` (single draw pass, not a view per node) plus a layered
Sugiyama layout computed once in `LearningCore` and cached. Nodes are hit-tested against the
cached layout rects, so a 400-node graph stays at 120 fps. See
[Performance § 5](13-performance.md#10-known-traps-and-their-fixes).

---

## S07 — Review

```
┌───────────────────────────────────────────────────────────────────────────┐
│  ✕   Review                       ▓▓▓▓░░░░░░░░  9 / 37        ⏱ 3:41       │
├───────────────────────────────────────────────────────────────────────────┤
│                                                                            │
│                                                                            │
│         Why does BFS give shortest paths on unweighted graphs?             │
│                                                                            │
│                                                                            │
│                          [ Show answer  ␣ ]                                │
│                                                                            │
│  ─────────────────────────────────────────────────────────────────────    │
│  DSA › Shortest paths        seen 4×      last 12d ago                     │
└───────────────────────────────────────────────────────────────────────────┘

                              after reveal ↓

┌───────────────────────────────────────────────────────────────────────────┐
│         Because nodes are dequeued in non-decreasing distance order,       │
│         so the first time you reach a node is via a minimum-edge path.     │
│                                                                            │
│    Again (<1m)      Hard (2d)      Good (6d)      Easy (14d)               │
│        1                2              3              4                    │
└───────────────────────────────────────────────────────────────────────────┘
```

Intervals are shown *on the buttons*, computed live by FSRS. Seeing the consequence before
choosing is what makes honest self-rating possible.

**Load smoothing:** when 140 cards come due after a week away, the queue shows 40 (the
configured cap) and says: *"140 due — showing 40 today, the rest spread over 4 days. This
is fine; nothing is lost."* Backlog panic is the single most common reason people abandon
SRS, and it's entirely a UI problem.

---

## S08 — Mistakes

```
┌───────────────────────────────────────────────────────────────────────────┐
│  Mistakes                    ▾ all skills  ▾ 90 days  ▾ by frequency       │
├───────────────────────────────────────────────────────────────────────────┤
│  PATTERNS                                                                  │
│  ┌──────────────────────────────────────────────────────────────────────┐ │
│  │ ⚠ Off-by-one in loop bounds                     ×9   ↗ worsening     │ │
│  │   procedural · DSA · first 3 Jun, last 2 days ago                    │ │
│  │   ▁▁▂▃▅▇  occurrences per week                       [Drill]  [▾]    │ │
│  ├──────────────────────────────────────────────────────────────────────┤ │
│  │   Over-generalising local changes to global        ×6   → flat       │ │
│  │   conceptual · DSA · last 4 hours ago               [Drill]  [▾]     │ │
│  ├──────────────────────────────────────────────────────────────────────┤ │
│  │ ✓ Confusing actor isolation with thread safety     ×7   ↘ improving  │ │
│  │   conceptual · Swift · none in 21 days              [Drill]  [▾]     │ │
│  ├──────────────────────────────────────────────────────────────────────┤ │
│  │   Misreading constraint bounds                     ×3                │ │
│  │   misread · DSA · not enough data for a trend                        │ │
│  └──────────────────────────────────────────────────────────────────────┘ │
│                                                                            │
│  BY CATEGORY (90 days)                                                     │
│   conceptual ▓▓▓▓▓▓▓▓▓▓▓▓ 34    careless ▓▓▓▓▓▓ 17    recall ▓▓▓▓ 11      │
│   procedural ▓▓▓▓▓▓▓▓ 22        misread  ▓▓▓ 8         time   ▓▓ 5        │
│                                                                            │
│  RECENT (unclustered)                                            [12] ▾    │
└───────────────────────────────────────────────────────────────────────────┘
```

Note the fourth pattern: **"not enough data for a trend"** rather than a fabricated arrow.
`FR-MIS-06`. With one user, most patterns will sit below the threshold for a long time, and
showing a confident trend on n=3 is how an app teaches you to distrust it.

---

## S10 — Insights

```
┌───────────────────────────────────────────────────────────────────────────┐
│  Insights                       [Day] [Week] [Month] [Year]    ▾ all       │
├───────────────────────────────────────────────────────────────────────────┤
│  ACTIVITY                                                                  │
│   Aug ▢▣▣▤▥▣▢ ▢▣▤▥▥▣▢ ▣▤▥▦▦▤▢ ▣▣▤▥▦▤▢                                    │
│   Jul ▢▢▣▣▤▢▢ ▣▤▥▥▤▣▢ ▢▣▣▤▤▣▢ ▣▤▤▥▣▢▢     ▢ none  ▦ 90+ min             │
│                                                                            │
│  ┌──────────────────────────────┬───────────────────────────────────────┐ │
│  │ RETENTION CURVE              │ ACCURACY vs DIFFICULTY                │ │
│  │ 100%┤●●                      │ 100%┤●                               │ │
│  │     │  ●●●                   │     │  ●●                            │ │
│  │  75%┤     ●●●●               │  75%┤     ●●●   ← target band        │ │
│  │     │         ●●●●●          │     │        ●●                      │ │
│  │  50%┤              predicted │  50%┤          ●                     │ │
│  │     └─1──7──14──30──60d      │     └easy─med─hard─expert            │ │
│  │  actual 88% · model says 85% │  You're at 79% overall — in band     │ │
│  └──────────────────────────────┴───────────────────────────────────────┘ │
│                                                                            │
│  ┌──────────────────────────────┬───────────────────────────────────────┐ │
│  │ SKILL RADAR                  │ REVIEW FORECAST                       │ │
│  │        Graphs                │  60┤     ▓                            │ │
│  │       ╱   ╲                  │  40┤  ▓  ▓  ▓                         │ │
│  │  DP ─── ● ─── Trees          │  20┤▓ ▓  ▓  ▓ ▓ ▓                     │ │
│  │       ╲   ╱                  │    └──────────────── next 14 days      │ │
│  │       Sorting                │  Peak Thu — consider 15 today          │ │
│  └──────────────────────────────┴───────────────────────────────────────┘ │
│                                                                            │
│  THIS MONTH                                                                │
│   Focus 22h 40m   ▲18%      Velocity 3.1 concepts/10h   ⓘ n=14, ±0.9      │
│   Consistency 71% (20/28d)  Calibration +0.12 slightly overconfident      │
│   Cost $6.42                Items 412 · 78% correct                        │
└───────────────────────────────────────────────────────────────────────────┘
```

Every metric carries its sample size and uncertainty where one exists. The retention curve
plots **actual against the FSRS model's prediction** — that comparison is the honest way to
show whether the scheduler is working for you.

---

## S11 — Learner Model

```
┌───────────────────────────────────────────────────────────────────────────┐
│  What I've learned about you              62 traits · 4 pinned · ⚙ decay  │
│  ┌──────────────────────────────────────────────────────────────────────┐ │
│  │ Everything here is editable and deletable. It shapes how I teach.    │ │
│  └──────────────────────────────────────────────────────────────────────┘ │
├───────────────────────────────────────────────────────────────────────────┤
│  HOW YOU LEARN                                                             │
│   Concrete code before abstract theory     ▓▓▓▓▓▓▓▓░  0.83  n=41  📌      │
│     └ 41 sessions: you skip theory-first explanations 68% of the time      │
│                                              [Evidence] [Edit] [Delete]    │
│   Analogies help                           ▓▓▓▓▓▓░░░  0.61  n=18          │
│   Prefers 20–30 min sessions               ▓▓▓▓▓▓▓░░  0.74  n=63          │
│   Handles interleaving well                ▓▓▓▓▓░░░░  0.52  n=22          │
│                                                                            │
│  WHEN YOU'RE SHARP                                                         │
│   Best hours 09:00–11:30                   ▓▓▓▓▓▓▓░░  0.71  n=88          │
│     └ accuracy 84% vs 71% outside this window                              │
│   Accuracy falls after 35 min continuous   ▓▓▓▓▓░░░░  0.58  n=34          │
│   Weekend sessions get abandoned more      ▓▓▓░░░░░░  0.34  n=11  ⓘ low   │
│                                                                            │
│  PATTERNS                                                                  │
│   Slightly overconfident on medium items   ▓▓▓▓▓▓░░░  0.66  n=140         │
│   Rushes the last 3 items of a session     ▓▓▓▓░░░░░  0.44  n=27          │
│                                                                            │
│  FADING (no recent evidence)                                        [3] ▾  │
└───────────────────────────────────────────────────────────────────────────┘
```

This screen is the trust contract of the entire app. Every belief the AI holds is listed,
scored, evidenced, and revocable. Nothing about you exists in a prompt that isn't visible
here.

---

## S12 / S13 — Library and Reader

```
┌────────────────┬──────────────────────────────────────────────────────────┐
│ ALL (147)      │  Graph Algorithms.pdf                    ▸ p.12 of 340   │
│ ▸ PDFs     34  │ ────────────────────────────────────────────────────────│
│ ▸ Notes    62  │                                                          │
│ ▸ Code     29  │  22.2  Breadth-first search                              │
│ ▸ Images   14  │                                                          │
│ ▸ Data      8  │  Given a graph G = (V, E) and a distinguished source     │
│ ────────────── │  vertex s, breadth-first search systematically explores  │
│ Private     3  │  ▌the edges of G to discover every vertex reachable▐     │
│ Unindexed   2  │  from s…                                                 │
│ ────────────── │                                                          │
│ 🔍 bfs proof   │  ┌────────────────────────────────────────────────────┐ │
│                │  │ 💬 Linked to: BFS · Shortest paths                 │ │
│ ▸ CLRS.pdf     │  │ ✎ Your note, 3 Aug: "this is the invariant I keep  │ │
│   §22.2 p.594  │  │   forgetting"                                       │ │
│   §22.3 p.603  │  └────────────────────────────────────────────────────┘ │
│ ▸ Graph Alg…   │                                                          │
│   p.12 ★       │  [Ask about this] [Make cards] [Link concept] [Quote]    │
└────────────────┴──────────────────────────────────────────────────────────┘
```

Search results show **why** each hit matched (keyword / semantic / both) — hybrid search
that can't explain itself is indistinguishable from random.

---

## S14 — Chat

```
┌───────────────────────────────────────────────────────────────────────────┐
│  ✳ Tutor    ▾ mode: Tutor  ▾ DSA         local · qwen3:8b · unlimited  ⋯     │
├───────────────────────────────────────────────────────────────────────────┤
│  You                                                                       │
│   why is dijkstra wrong with negative edges? i know it is but not why      │
│                                                                            │
│  Praxis                                                                    │
│   Good — "I know it but not why" is exactly the gap worth closing.         │
│                                                                            │
│   Dijkstra's correctness rests on one claim: when you pop a node from      │
│   the priority queue, its distance is final. That holds only if every      │
│   edge is non-negative, because then any path leaving the settled set      │
│   can only get longer…                                                     │
│                                                                            │
│   Here's the smallest counterexample. Try it before I finish:              │
│                                                                            │
│      A ──5──► B          What does Dijkstra return for C?                 │
│      │        │          What's the true answer?                          │
│      2       −4                                                            │
│      ▼        ▼                                                            │
│      C ◄──────┘                                                            │
│                                                                            │
│   ▸ From your library: CLRS §24.3, p.659                                   │
│   ⓘ Related to your mistake pattern "over-generalising local changes"      │
│                                                                            │
│   [Make a card]  [Add to DSA]  [Quiz me on this]  [Too abstract]           │
├───────────────────────────────────────────────────────────────────────────┤
│  Ask anything…                                        ⌘↩ send   ⌥⌘M model │
└───────────────────────────────────────────────────────────────────────────┘
```

The tutor **asks before it tells**. That's the pedagogy encoded in the system prompt
([09-prompt-architecture.md](09-prompt-architecture.md)), and it's the single biggest
behavioural difference from a generic chat assistant.

Model and running cost are visible on every message. Modes (Tutor / Coach / Interviewer /
Reviewer / Study partner) change the system prompt and the routing tier.

---

## S17 — Settings

Seven panes: **General · AI Models · Learning · Library · Privacy & Security · Backup ·
Diagnostics**.

```
┌────────────────┬──────────────────────────────────────────────────────────┐
│ General        │  AI Models                                               │
│ ▸ AI Models    │ ────────────────────────────────────────────────────────│
│ Learning       │  SPEND                                                   │
│ Library        │   Ceiling  [$0.00]  🔒 zero-spend — paid models blocked  │
│ Privacy        │   Spent this month  $0.00                                │
│ Backup         │   ☐ Local-only mode (never use cloud, even free)         │
│ Diagnostics    │                                                          │
│                │  PROVIDERS                              trains on data?  │
│                │   ✓ Ollama       localhost:11434  qwen3:8b,+2  ● no      │
│                │   ✓ Gemini free  key ••••4f2a     flash,lite   ● ⚠ yes   │
│                │   ✓ Groq free    key ••••91c7     llama,qwen   ● ⚠ yes   │
│                │                                          [+ Provider]    │
│                │                                                          │
│                │  QUOTA TODAY                                             │
│                │   Gemini  ▓▓▓▓▓▓▓░░░  71% left   resets 00:00 PT         │
│                │   Groq    ▓▓▓▓░░░░░░  44% left   resets in 3h 12m        │
│                │   Local   ▓▓▓▓▓▓▓▓▓▓  unlimited                         │
│                │                                                          │
│                │  ROUTING                             [Reset to defaults] │
│                │   Embeddings                  T0 device   bge-small      │
│                │   Tagging & classification    T1 local    qwen3:8b       │
│                │   Grading (free text)         T1 local  · T2 on dispute  │
│                │   Weekly narrative            T1 local    qwen3:8b       │
│                │   Item generation             T2 free     gemini-flash   │
│                │   Verification                T2 free     groq/llama     │
│                │   Tutoring                    T2 free  · T1 when spent   │
│                │   Concept graph / roadmap     T2 free  · T0 ordering     │
│                │                                                          │
│                │  ⚡ 91% of calls ran on unlimited tiers. 22 free req/day. │
│                │                                        [Run evals ▸]     │
└────────────────┴──────────────────────────────────────────────────────────┘
```

Two things this pane makes unavoidable: the **`trains on data?`** column, because that's the
real price of a free tier ([10 § 8](10-model-routing.md#8-the-privacy-cost-of-free-tiers)),
and the **quota bars with reset times**, because quota — not money — is what runs out.
`Local-only mode` is one checkbox and it makes the privacy question moot at a quality cost.

---

## S18 — Command Palette (⌘K)

```
        ┌────────────────────────────────────────────────────────┐
        │  ⌕  bfs                                                │
        ├────────────────────────────────────────────────────────┤
        │  ACTIONS                                               │
        │   ▶ Study "BFS"                                    ⏎   │
        │   ✎ Add card to "BFS"                                  │
        │   ⚡ Drill BFS mistakes                     3 mistakes  │
        │  CONCEPTS                                              │
        │   ◐ BFS                          DSA › Graphs      78  │
        │   ◑ BFS on grids                 DSA › Graphs      22  │
        │  LIBRARY                                               │
        │   ▤ CLRS.pdf §22.2               "breadth-first…" p.594│
        │   ▤ Graph Algorithms.pdf                          p.12 │
        │  CARDS                                                 │
        │   ↺ Why does BFS give shortest paths?       due today  │
        └────────────────────────────────────────────────────────┘
```

Backed by FTS5 across concepts, items, cards, documents, and commands, plus a static command
registry. Sub-30 ms, keyboard-only, never touches the network.

---

## S20 — Diagnostics & Recovery

Shown automatically at launch after an unclean shutdown; otherwise reachable from Settings.

```
┌───────────────────────────────────────────────────────────────────────────┐
│  ⚠  Praxis didn't shut down cleanly last time                              │
│                                                                            │
│   Database integrity          ✓ ok           checked in 240 ms             │
│   Interrupted session         ✓ recovered    DSA, 11 min in, item 8        │
│   Unsaved answer              ✓ restored     47 characters                 │
│   Queued AI jobs              3 requeued                                   │
│   Last verified backup        2 h ago        14.2 MB                       │
│                                                                            │
│                      [Resume session]        [Restore backup…]             │
└───────────────────────────────────────────────────────────────────────────┘
```

---

## 3. Visual design system

Deliberately restrained. This is a tool used daily for years; decoration becomes noise.

| Token | Value |
|---|---|
| Type | SF Pro (UI) · SF Mono (code) · New York (long-form reading in Learn segments) |
| Scale | 11 / 13 / 15 / 17 / 22 / 28 / 34 |
| Spacing | 4-pt grid; 8/12/16/24/32 for layout |
| Corner radius | 6 (controls) · 10 (cards) · 14 (sheets) |
| Colour | System semantic colours + `NSVisualEffectView` materials. One accent, user-selectable. Mastery uses a single-hue sequential ramp — never red/green alone (`NFR-USA-06`) |
| Elevation | Material + 1 px hairline; no drop shadows except sheets |
| Motion | 180–260 ms, `.smooth`/`.snappy`; **all motion honours Reduce Motion** |

**Animation policy:** motion is used only to (a) preserve object identity across a layout
change, (b) direct attention to a change the user didn't cause, (c) confirm a destructive
action was captured. Never decorative, never on a repeating loop, never blocking input.

**Empty states** always offer the next action, never just an illustration. **Error states**
always state what happened, what it means, and what to do — three lines, no jargon, no
error codes without a copy button.
