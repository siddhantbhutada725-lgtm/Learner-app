# 00 — Vision

## The problem

Learning a hard skill alone is inefficient in ways that are invisible while you're doing it.
The failure modes are well documented and almost universal:

1. **You cannot see your own ignorance.** The Dunning-Kruger effect isn't about stupidity —
   it's that assessing competence requires the competence. So you study what feels
   productive rather than what's actually blocking you.
2. **Re-reading feels like learning and isn't.** Fluency with material is mistaken for
   knowledge of it. Retrieval practice beats review by a wide margin, and almost nobody
   does it voluntarily because it feels worse.
3. **You forget on a schedule you can't perceive.** Without scheduled retrieval, most of
   what you learn decays within weeks. You then re-learn it, and count that as progress.
4. **Your mistakes are not aggregated.** You make the same conceptual error in January and
   in June and never notice it's the same error, because nothing is keeping the ledger.
5. **Difficulty is almost never calibrated.** You spend hours in the comfort zone (too easy,
   no learning) or the panic zone (too hard, no learning) instead of the ~85%-success band
   where learning rate peaks.
6. **Nothing tells you to stop.** No syllabus ever says "this topic is not worth your time,
   skip it." So you finish courses instead of acquiring capability.

A good human mentor fixes all six. A good human mentor is expensive, scarce, and does not
have perfect recall of your last 400 practice attempts.

## The thesis

An AI system with **perfect memory of your entire learning history** and **evidence-based
pedagogy encoded in software** can close most of that gap — not by being smarter than a
human mentor, but by being *always present and never forgetting*.

The leverage is not the language model. The leverage is the longitudinal record. A model
with no memory of you is a search engine with better manners. A mediocre model with three
years of your attempt history, mistake taxonomy, and retention curves is a tutor.

> **This is the single most important idea in the project: the data model is the product.
> The LLM is a replaceable component.** Models will get better and cheaper every year and
> you will swap them out. Your learning history is irreplaceable. Everything in this
> architecture follows from protecting and exploiting that asset.

## What Praxis is

A **local-first macOS application** that:

- Maintains a durable, structured model of what you know, at concept granularity
- Schedules what you practice using retention science, not intuition
- Calibrates difficulty to keep you in the productive-struggle band
- Records, classifies, and clusters every mistake you make, forever
- Generates unlimited practice at exactly the right level
- Ingests your own documents and links them into the same concept graph
- Tells you what to study next, what to revise, and — crucially — **what to stop doing**
- Shows its reasoning for all of the above, with every claim traceable to evidence

## What Praxis is not

Being explicit here prevents scope collapse later.

| Not | Because |
|---|---|
| A course platform / content library | Content is generated or ingested, never curated by us |
| A multi-user or commercial product | Single user, single machine. No accounts, no server, no auth |
| A note-taking app | Notes exist only as retrieval substrate, not as a primary surface |
| A chat wrapper | Chat is one surface among ten; the engine is the product |
| A replacement for building real things | It optimizes *practice*; shipping real projects remains on you |
| A cloud service | The database never leaves your machine unless you export it |
| A general productivity tool | No tasks, no email, no calendar beyond study scheduling |

## Success criteria

Vague goals produce vague software. These are the measurable ones.

### Product outcomes (measured after 90 days of real use)

| # | Outcome | Target |
|---|---|---|
| O1 | Sessions started per week | ≥ 5, sustained over 8 weeks |
| O2 | Median session completion rate | ≥ 80% (started sessions that reach recap) |
| O3 | 30-day retention on reviewed concepts | ≥ 85% first-attempt correct on scheduled reviews |
| O4 | Repeat-mistake rate | Declining trend on the top-10 mistake patterns |
| O5 | Difficulty calibration | 75–90% of graded attempts correct (the target band) |
| O6 | Trust | You act on the "study next" recommendation ≥ 70% of the time |

**O6 is the real one.** If the app's recommendations are ignored, everything else is
decoration. It is also the metric most at risk — see [Risks](17-risks-and-weaknesses.md).

### Engineering outcomes

| # | Outcome | Target |
|---|---|---|
| E1 | Cold start to interactive | < 400 ms |
| E2 | Idle resident memory | < 180 MB |
| E3 | Full core functionality with no network | 100% except item *generation* |
| E4 | Data loss events after hard kill (`kill -9`) | 0, across a 200-iteration harness |
| E5 | Monthly AI spend | Under the configured ceiling, enforced in code |
| E6 | Third-party dependencies | ≤ 4 |

## Design principles

These are tie-breakers. When two designs are otherwise equal, the one that better satisfies
a higher-numbered principle wins.

1. **The database is the truth.** UI, caches, and AI outputs are all derived and disposable.
   Anything that cannot be rebuilt from the database is a bug.
2. **The app works when AI is unavailable.** Every AI feature has a defined degraded mode.
   No screen shows a spinner because a remote model is slow.
3. **No unexplainable numbers.** Any score, ranking, or recommendation is clickable through
   to the evidence. If a number can't be explained, it doesn't ship.
4. **Cheapest capable model.** Route to the smallest model that passes the capability's eval.
   Escalate on failure, never by default.
5. **Boring where it doesn't matter.** Novel architecture is spent only on the learning
   engine and the AI layer. Everything else uses the obvious approach.
6. **Deletion is always recoverable.** Soft-delete plus an inverse-operation journal. The
   app should never make you afraid to press a button.
7. **Measure before optimizing, but budget before building.** Every subsystem gets a
   performance budget in advance ([13-performance.md](13-performance.md)); optimization is
   driven by Instruments, not by guessing.
8. **Honest about uncertainty.** Low-confidence inferences are presented as questions, never
   as conclusions. "Your last four sessions ended early — lighter week?" not "You are
   burning out."

## The five-year test

Every architectural decision in this document set was checked against one question:

> *If I open this app in 2031, having swapped every AI model three times, will my 2026
> learning history still be intact, queryable, and useful?*

That test is what produces: an append-only event journal, versioned prompts logged with
every call, provenance on every generated item, SQLite over any proprietary store, and a
hard separation between the domain core and the AI layer.
