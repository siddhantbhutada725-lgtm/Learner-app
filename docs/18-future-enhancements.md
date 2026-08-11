# 18 — Future Enhancements

Everything deliberately deferred, with the reason and an honest estimate. Nothing here is
needed for the app to be excellent.

Ranked within tiers by **value ÷ effort**.

---

## Tier 1 — Likely worth building after v1

### ~~Sandboxed code runner~~ — **moved into M4**
The DSA-first decision promoted it from "nice to have" to the core loop. It is no longer a
future enhancement. See [16 § M4](16-roadmap-and-milestones.md#m4--session-engine--code-4-weeks).

### 1. External problem import (2 weeks) — **promoted to top**
Codeforces API, Exercism, freeCodeCamp, Project Euler, MDN — the legally clean sources
([01 § 7](01-prd.md#7-external-question-sources--the-honest-position)).
**Why it moved up under zero spend:** these problems are free, legal, unlimited, and consume
**no free-tier quota at all**. They are the cheapest practice volume available. They also give
Elo an external difficulty calibration — a Codeforces rating is ground truth in a way a
generated item never is.

### 2. Interview simulation (1.5 weeks)
Timed sessions, no hints, rubric-scored transcript with a post-mortem. Optionally voice via
`SFSpeechRecognizer` + `AVSpeechSynthesizer`.
**Why deferred:** it's a distinct session type on top of the session engine, valuable only
when the underlying content pipeline is solid.

### 3. Retrieval-first session template (2 days)
Open every session by testing the previous session's material before introducing anything
new. **The best value-per-day item in this entire document** — it's a template change, and
retrieval practice is the most robustly supported finding in the learning literature.

### 4. "Explain it back" (4 days)
After learning a concept, write the explanation yourself; graded against a rubric.
Combines the generation effect with self-explanation, and produces the richest mistake data
of any item type.

### 5. Interference detection (4 days)
Detect concept pairs you systematically confuse (from the mistake data — it's already there),
then drill them **together** rather than separately. Discrimination training is substantially
more effective than isolated practice for confusable material.

### 6. Concept graph visualisation — S06 (1 week)
Designed but deferred. Genuinely useful for seeing structure; not needed to learn.

---

## Tier 2 — Only if the need proves real

### ~~Multi-device sync~~ / ~~iOS companion~~ — **closed**
D1 answered: one Mac. Sync is not deferred, it is out of scope
([ADR-013](19-decision-log.md#adr-013-defer-multi-device-sync)). The design remains recorded
in [11 § 8](11-offline-and-sync.md#8-multi-device-sync-deferred) and the schema stays
sync-compatible, should that ever change.

### 7. Local model fine-tuning (3 weeks)
Fine-tune a small model on your own accumulated data — your mistake classifications, your
confirmed items, your explanation preferences. MLX makes LoRA on-device feasible.
**Why interesting:** after two years you'd have thousands of labelled examples of what a good
explanation looks like *for you*. That's a genuinely novel capability no cloud model has —
and under a zero-spend constraint, improving the local tier is the only way quality goes up.
**Why deferred:** needs years of data first. This is a 2028 idea, and it's the strongest
argument for the data-model-is-the-product thesis in [00-vision.md](00-vision.md#the-thesis).

### 8. Handwriting input (2 weeks)
Maths and diagrams on a trackpad or iPad-as-tablet via `PencilKit` + Vision. Valuable for
mathematics specifically; useless otherwise.

### 9. Video content integration (2 weeks)
Import a YouTube URL → transcript → chunk → index alongside documents. Timestamp-linked
citations.
**Caution:** transcript availability and ToS vary. Links + user-provided transcripts only.

### 10. Project mode (3 weeks)
Track real projects as first-class learning artefacts — the answer to weakness W6
([17 § 4](17-risks-and-weaknesses.md#4-weaknesses-in-this-design-self-critique)). Link
project work to concepts, use shipped code as evidence of mastery.
**Why interesting:** it addresses the biggest conceptual gap in the whole design.
**Why hard:** "did you actually learn from building this" is not mechanically assessable.

---

## Tier 3 — Speculative

### 11. Multi-agent tutoring
A tutor and a skeptic debating an explanation in front of you. Occasionally illuminating,
mostly 3× the cost for a novelty.

### 12. Knowledge-graph reasoning across skills
Detect that "eigenvectors" in Linear Algebra and "PCA" in ML are the same idea, and unify
their scheduling. Genuinely valuable *if* cross-skill concept resolution works reliably —
which is a hard, unproven problem.

### 13. Predictive interview readiness
"You're at 71% readiness for a senior backend interview." Requires calibration data against
actual interview outcomes, which you can't get from n=1. Would be a confident number with
nothing behind it — exactly what [00-vision.md](00-vision.md#design-principles) principle 3
forbids.

### 14. Collaborative / social features
Explicitly rejected. Single-user is a feature — it removes accounts, auth, moderation,
privacy surface, and server costs. Adding people would change what this is.

### 15. Web or cross-platform version
Would mean abandoning SwiftUI, Core ML, and the native integration that makes the app feel
like a first-party tool. The correct answer is no.

---

## Ideas explicitly rejected

Recorded so they don't get re-proposed.

| Idea | Why rejected |
|---|---|
| Gamification (XP, badges, levels, leaderboards) | Reliably produces a short engagement spike and faster long-term decline. Extrinsic motivation crowds out intrinsic. Streaks with freeze days are the maximum acceptable dose |
| Social / sharing / competition | See #14 |
| A generic AI agent with open tool access | Security surface ([14 § 5](14-security.md#5-prompt-injection)) and unpredictability, for capability the closed set already provides |
| Learning-style matching (visual/auditory/kinaesthetic) | Not supported by the evidence. The learner model tracks measurable behaviour instead ([17 § R6](17-risks-and-weaknesses.md#r6--personality-adaptation-becomes-pseudo-science--l3--i3--9)) |
| Web scraping for content | Legally risky, technically fragile, permanently expensive to maintain ([01 § 7](01-prd.md#7-external-question-sources--the-honest-position)) |
| A plugin system | YAGNI for one user; creates an ABI to maintain forever |
| Cloud sync via a custom backend | Server, auth, hosting, and a privacy surface — to solve a problem CloudKit solves for free if it ever needs solving |
| Real-time collaborative study | Single-user by design |
| An in-app model downloader / manager | Ollama does this well. Reimplementing it is pure cost |
| Automatic web research during sessions | Latency, cost, and a prompt-injection vector, for content of unknown quality |

---

## The 2030 question

If this app is still in daily use in five years, the thing that will make it irreplaceable is
not any feature listed here. It's the accumulated record: ~50,000 attempts, ~15,000 mistakes
classified into patterns, ~200,000 reviews, and a mastery model built from all of it.

That record enables things that can't be built on day one at any price:

- "Show me every concept I've forgotten twice" — a query, not a feature
- "What kind of mistake do I make in my third hour of study?" — answerable from the journal
- "Which explanations actually worked for me?" — training data for #10
- "Am I learning faster than I was in 2027?" — the only version of that question with a real
  answer

**That's the reason the event journal, the provenance tracking, and the versioned prompts
exist.** They cost complexity today and they are the only things on this list that cannot be
added later.
