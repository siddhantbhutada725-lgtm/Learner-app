# 17 — Risks, Weaknesses & Honest Critique

You asked for weaknesses to be pointed out. This document is the useful part of the set —
the rest describes what to build; this describes where it will hurt.

Risks are rated **L**ikelihood × **I**mpact, both 1–5. Score ≥ 12 gets an explicit mitigation
with an owner milestone.

---

## 1. The biggest risk: scope

| | |
|---|---|
| **R1 — The brief describes 3–5 years of solo work** | L5 × I5 = **25** |

This is the risk that kills the project, and it dwarfs every technical concern below.

The brief asks for: adaptive learning, spaced repetition, mistake analytics, personality
modelling, multi-model AI routing, a document knowledge base with RAG, a 30-day planner,
analytics dashboards, an interview simulator, a code runner, external content curation,
offline sync, undo/redo, crash recovery, and a first-party-quality macOS UI. Any three of
those is a product. All fourteen is a company.

**What actually happens without a hard cut:** four months in, six subsystems are 70% done,
none are usable end-to-end, the app has never been used for real learning, and momentum
dies. This is the single most common failure mode for ambitious personal projects and it is
worth more attention than any architectural decision in these documents.

**Mitigation — the only one that works:**

1. **M0–M5 only, then stop and use it for two weeks.** [Roadmap § M5](16-roadmap-and-milestones.md#m5--memory--mvp-2-weeks).
   With DSA-first this is ~14 weeks, not 12.
2. **Refuse to start M6 until the MVP has 14 days of real usage.** Not demo usage.
3. Treat the deferred list as genuinely deferred, not as "soon".
4. Accept that the knowledge base (M7) may never be built, and that this would still be a
   successful project.

**The uncomfortable version:** if you build only M0–M5 and use it daily for a year, you will
have gotten more value than if you build all of M0–M10 and use it for a month.

---

## 2. Product risks

### R2 — You stop trusting the recommendations · L3 × I5 = **15**

The app's entire value is that "study this next" is better than your own judgement. The first
time it confidently recommends something obviously wrong, trust drops sharply and is hard to
recover.

*Sources of wrongness:* small-n Elo noise; a mis-generated concept graph with wrong
prerequisites; mastery scores computed from unverified items; propagated θ estimates treated
as measured.

**Mitigation:** every recommendation ships with `[Show evidence]` and `[Disagree]`.
Disagreement is recorded and adjusts weights. Mastery is suppressed below 8 attempts.
Propagated estimates are visually distinct from measured ones. **The design principle "no
unexplainable numbers" exists specifically to contain this risk** — a wrong recommendation
you can inspect and correct is recoverable; an opaque one isn't.

### R3 — AI-generated content quality is mediocre · L4 × I4 = **16**

Generated questions can be ambiguous, have multiple defensible answers, test trivia instead
of understanding, or be subtly wrong — especially in mathematics and anywhere precision
matters.

**Mitigation:** the verification pipeline ([08 § 7](08-ai-architecture.md#7-item-verification)),
`unverified` items never affecting mastery, one-keystroke reject, per-model rejection-rate
tracking with automatic demotion, and the eval harness measuring generation quality before a
model becomes the default.

**Residual risk is real.** Two models can agree on a wrong answer. Mathematics generation in
particular may prove unusable at T2, in which case: use the strongest free model available, or import
curated problems for maths and generate only for programming. **Decide this empirically at
M4, not now.**

### Measured, M3 (12 Aug 2026) — the first real end-to-end run

`M3FlowLiveTests` runs "Swift concurrency" through graph → probes → placement → roadmap
against `qwen3:8b`. **The machinery held; the model's output is the weak link**, in three
specific ways worth naming because they are what to fix, not general disappointment.

**1. The graph looked far too sparse:** 18 concepts, **5 prerequisite edges**. Nearly every
concept came back unconnected.

**2. One edge was inverted, and it visibly broke the plan.** The model made *"shipping async
code"* — its own expert-level, 60-minute capstone — a prerequisite of *"actor isolation"*.
The ordering is correct given that edge, so the capstone landed on **day 3**, before the
concept it is supposed to conclude. Cycle repair cannot catch this: an inverted edge is
perfectly acyclic.

**3. At least one probe answer key is wrong.** A probe asks what is true of `async`
functions and keys *"They can be called from a synchronous context"* as correct — which is
not true of a direct call. A wrong key silently places the learner *lower* than they are, and
the diagnostic has no way to notice. This is `VerifyItem`'s job and it does not exist until
M4; until then, a placement built on generated probes is provisional in a way the current
"provisional" label does not capture.

> ### ⚠️ Findings 1 and 2 were wrong, and the reason matters more than the findings
>
> They came from **a single generation**. `Evals/generate_concept_graph` (13 Aug 2026) ran
> the same prompt and model over three skills, three times each:
>
> | | dogfooding (n=1) | n=9 |
> |---|---|---|
> | edge density | 0.28 | **1.11**, range 0.50 – 3.00 on identical input |
> | direction | 4 of 5 correct | **92%** — one inversion in thirteen matched pairs |
> | coverage | not measured | **15%**, and it barely moves |
>
> Generation on this task varies **sixfold run to run** at temperature 0.2. The sparse graph
> was the bottom of that range read as if it were the model's behaviour.
>
> Inverted edges are the more interesting correction, because **the intermediate reading was
> also wrong**. At n=4 there were zero inversions and this section briefly claimed the
> inverted capstone had been a one-off. At n=9 one appeared — *"actor isolation"* before
> *"actor"*. So inversion is real and rare (~8%), which is worse than either "systematic" or
> "never": too infrequent to catch in casual review, frequent enough that a user building
> several skills will hit one, and invisible to cycle repair because an inverted edge is
> perfectly acyclic.
>
> Four conclusions were drawn from too few samples across two days — sparse graphs, inverted
> edges, a "truncation" that was more variance, and then "zero inversions". All four were
> wrong, including the one written while correcting the others.
>
> **This is the same class of error as the reasoning-token artifact in § R7 below**, and it
> is the one to guard against when reading any of these numbers: a single generation measures
> the dice. `Tools/run-evals --repeat N` exists because of this, and the graph eval reports
> density as a range rather than a mean so a wide spread cannot hide inside an average.

### What the graph eval actually shows

Scored on **edges and coverage, not names** — a grader checking whether concept names looked
sensible would have passed every one of these generations.

**Coverage is the real, stable failure: 15%** of uncontroversial reference pairs, and it is
the one number that does not move — across nine runs, three skills, and both prompt versions
it stayed inside 15–25% while density swung sixfold. The model omits the core of the subject.
Asked for data
structures and algorithms at *"technical interview depth"* it produced *Variables, Control
Flow, Loops, Conditionals, Strings, Objects* — an introductory programming syllabus — with no
dynamic programming, tree traversal, BFS, DFS, or shortest paths. Asked for Swift concurrency
it never produced structured concurrency, cancellation, `Sendable`, reentrancy, or data races.

**It pads to `target_count` with near-duplicates.** One run returned *actor isolation*,
*actor isolation rules*, *actor isolation exceptions*, *actor isolation testing*, *actor
isolation patterns*, *actor isolation best practices*, *actor isolation debugging*, and
*actor isolation deployment* — eight variants of one idea. `ConceptGraphNormalizer` correctly
refuses to merge these (they are genuinely different strings, and over-merging is the worse
error), so they reach the user.

**A prompt revision made it worse, instructively.** `generate_concept_graph_v2.md` leads with
"what would a practitioner actually list", demotes the count to a guide, and names the padding
failure explicitly. The model followed the letter and violated the spirit — it padded with
*compound* qualifiers instead: *"async/await in actors and completion handlers"*, *"async/await
in actors and nested async functions"*. Coverage did not improve. **The prompt is not the
lever at 8B.** The file is kept, unshipped, as the record of that experiment.

**Conclusion for M4 planning.** `generate_concept_graph` runs **once per skill** and
everything downstream depends on it, which makes it the cheapest possible place to spend
free-tier T2 quota — it is already that capability's preferred tier. Concept *selection*, not
edge density, is what a better model buys. If T2 is unavailable, the honest fallback is the
12 seed graphs plus manual authoring, which the capability already declares
(`whenDegraded: .computeLocally`) — and the M3 review screen exists precisely so a bad graph
is edited before it is ever persisted.

**What actually worked:** every structural guarantee. The persisted graph is acyclic, the
plan respects prerequisites, the placement recovered the simulated ability to within about
one standard error (θ 1043 ±99 against a true 1150) and terminated on precision at 13
questions, tested and inferred stayed separated, and second-hand inferences were labelled as
such. The roadmap's JSON failed validation and the T0 ordering took over silently and
correctly — which is exactly the degradation ADR-023 exists for.

**Conclusion for M4 planning:** the concept graph is the capability that most needs a better
model, and the cheapest fix is not a bigger local model — it is spending free-tier T2 quota
on `generate_concept_graph`, which is already its preferred tier and is called *once per
skill*. Edge quality, not concept naming, is the thing to evaluate. An eval set for
`generate_concept_graph` should score **edge density and edge direction**, not whether the
concept names look plausible.


### Measured, M6 (18 Aug 2026) — half the batches were never the model's fault

Every generation measurement so far has reported a parse rate around **50%**: v1 scored 50%
across 12 batches, v2 46% across 13. The recorded conclusion was that `qwen3:8b` "writes
broken JSON about half the time", and the local salvage in `OutputValidator` plus the repair
pass were built to live with it.

**It is not a model limitation. It is an unused feature.** Ollama accepts a JSON schema in
its `format` field and constrains sampling to that grammar. Measured on `generate_session_items_v2`,
three concepts, same model, same prompt, same options:

| | parse |
|---|---|
| as the app sends it | **1 / 3** |
| identical request with `format` | **3 / 3**, 7 items each |

Three per arm is a small sample and this file is emphatic about not reading those. The claim
here does not rest on the sample: with `format` set, the sampler cannot emit a token that
breaks the grammar, so malformed JSON is impossible **by construction** rather than merely
less frequent. What the sample shows is that nothing else broke when it was switched on —
item counts and latency were unchanged (209–256 s against 153–397 s).

**The plumbing has existed since M2 and nothing uses it.** `CompletionRequest.jsonSchema`
flows through `ProviderDispatcher` (gated on `model.supportsJSONSchema`) into
`OllamaProvider.body`, which sets `format`. No capability passes a schema, and
`supports_json_schema` defaults to `0` in `v003`, so the gate is shut on both sides. This is
the M4 lesson a fifth time: built, plumbed, tested, never wired.

Two full bodies were captured for the first time, because `notJSON` truncates its payload to
200 characters and nobody had seen one end to end. Both failures are ordinary:

- a **trailing comma** before `}` — the kind `OutputValidator.salvaged` already repairs;
- output ending at char 5444 of 5444 with the outer object never closed, at 1,173 output
  tokens against a 4,096 ceiling — the model stopping early, not a budget exhausted.

**What is not yet measured is whether item quality survives the constraint.** Parse is
settled; variety, difficulty calibration and distractor quality under grammar constraint are
not, and switching this on for every capability without measuring them would repeat the
error this section exists to warn about. The eval to settle it:

```bash
Tools/run-evals --capability generate_session_items --models qwen3:8b --repeat 3
```

### R4 — The novelty wears off · L4 × I4 = **16**

Learning-tool enthusiasm has a half-life. Week 1 is exciting; week 7 is a chore. This is a
behavioural risk, not a technical one, and no architecture fixes it.

**Mitigation:** Today is a single-action screen (friction kills habits). Review works
completely offline and with zero AI configured, so the daily minimum never depends on
anything. Sessions default to 25 minutes, not 60. Streaks have freeze days so one missed day
doesn't cascade into abandonment. No gamification beyond that — points and badges reliably
produce a short spike and a faster decline.

**Honest note:** the strongest retention mechanism is that the data becomes more valuable the
longer you use it. That's a real moat against quitting, and it's also an argument for getting
to M5 fast so accumulation starts.

### R5 — Analytics over one user are mostly noise · L4 × I2 = **8**

n=1 with ~20 data points a day. Most week-over-week movement is random. A dashboard that
shows confident trends over noise actively misleads.

**Mitigation:** `SampleGuard` gates every displayed trend; "not enough data" is a first-class
UI state; confidence intervals shown where they exist; comparison windows default to 28 days,
not 7.

### R6 — "Personality adaptation" becomes pseudo-science · L3 × I3 = **9**

The brief asks the AI to learn your personality, motivation, and learning style. Learning
*styles* specifically (visual/auditory/kinaesthetic) have been repeatedly tested and not
supported by evidence — matching instruction to a claimed style doesn't improve outcomes.

**Mitigation:** the learner model tracks **behaviourally observable, measurable** things —
when your accuracy is highest, how long before it degrades, whether you use "show code" after
theory, whether your confidence predicts correctness. All of those are real and measurable.
None of them are "you are a visual learner". Every trait requires linked evidence
([08 § 3](08-ai-architecture.md#3-the-learner-model)), which structurally prevents unfalsifiable
beliefs from accumulating.

---

## 3. Technical risks

### R7 — Local model quality disappoints · L4 × I3 = **12** → **15** after D2

Under zero spend the local tier carries grading, classification, tagging, card generation,
the weekly narrative, the study-partner mode, and every degraded rung of the ladder. All of
that depends on an 8B model being adequate — particularly at consistent structured output,
which is where small models are weakest.

**Mitigation:** the eval harness measures this *before* T1 is trusted for a capability. If
Qwen3 8B scores below the bar on `ClassifyMistake`, the options are: a larger local model
(Qwen3 14B, ~9 GB), spending scarce free-tier quota on it, or accepting heuristic
classification. **Under the zero-spend decision there is no paid escape hatch**, which is why
this risk rose to 15 — run the `classify_mistake` eval early in M2, not late.

### Measured, M2 (12 Aug 2026)

`Tools/run-evals --capability classify_mistake --models llama3.2:1b` → **20%** against a
0.80 bar, on the 10-case golden set. The model answers `conceptual` for almost everything,
including a fast-confident slip and an explicitly abandoned attempt.

Schema validity was **10/10**, so this is not a contracts problem — the JSON extraction and
validation layer works even against a 1B model. The model simply cannot make a seven-way
distinction that depends on reading latency and confidence as signals.

This is what the harness is for, and it turns R7 from a worry into a number. It does **not**
condemn T1 generally: llama3.2:1b is a 1B model and the routing table assumes Qwen3 8B.
Re-run against 8B before deciding. If 8B also lands below the bar, the honest options in
priority order are (1) Qwen3 14B, (2) spend free-tier quota on this capability, (3) ship the
heuristic fallback and label classifications as approximate.

### Measured again, M3 (12 Aug 2026) — Qwen3 8B, and a measurement bug

`qwen3:8b` scores **30%** against the same 0.80 bar, with 10/10 schema validity.
`llama3.2:1b` re-measures at 20%. So an 8B model does not rescue this capability, and option
(1) or (3) above is where `classify_mistake` is heading in M6.

**But the first run of this measurement returned 0%, and that number was an artifact worth
recording.** Qwen3 is a reasoning model: it emits its thinking as output tokens, and the eval
harness caps output at 200. It spent the entire budget thinking and returned an *empty
string* with `done_reason: length`, which reached `OutputValidator` as `notJSON("")` — a
result indistinguishable from a model that cannot follow the output contract. Two hours of
prompt work would have been spent on a prompt that was never the problem.

Fixed in three places, because the failure would have hit every capability, not just evals:

- `CompletionRequest.allowsReasoning`, **defaulting to `false`**. Every capability that parses
  a schema wants the answer, not the reasoning. The handful that produce prose opt in.
- `OllamaProvider` sends `think:` accordingly — harmless on models that don't reason.
- `ProviderError.outputBudgetExhausted`, thrown when content is empty and the model stopped
  on length. An empty string must never again be reported as a contract failure.

**The general lesson for the routing table:** an eval score is a measurement of the *whole
path*, not of the model. Before concluding a model is weak, confirm the harness gave it a
fair chance — output budget, thinking mode, and prompt version included.

### Measured again, M6 (18 Aug 2026) — 203 cases, and the 10-case number was flattering

The golden set went from 10 cases to **203**, balanced 29 per category. `qwen3:8b` scores
**18% macro**, not the 30% the 10-case set reported, with **203/203 schema validity**.

| | recall |
|---|---|
| conceptual | **100%** (29/29) |
| careless | 14% (4/29) |
| time_management | 7% (2/29) |
| recall | 3% (1/29) |
| procedural | **0%** (0/29) |
| misread | **0%** (0/29) |
| overconfidence | **0%** (0/29) |

**That 100% is not competence, it is the shape of the failure.** 192 of 203 answers were
`conceptual`. Across the whole run the model emitted only three distinct labels of the seven,
and **never once** produced `misread` or `overconfidence`. The conceptual row is at 100%
because a constant is right whenever the constant is the answer.

This is why the harness now reports **macro** agreement rather than accuracy. On a set that
happened to be conceptual-heavy — which real mistakes plausibly are — the identical behaviour
would have scored well, and micro accuracy would have been measuring the class balance.

**The cheapest explanation was tested and is wrong.** `conceptual` is listed first in the
prompt's category block, so the obvious reading is that a weak model picks the first item off
a list. `classify_mistake_reordered.md` is the same prompt with the seven reversed:

| | `conceptual` share | macro |
|---|---|---|
| conceptual listed first | 192/203 (95%) | 18% |
| conceptual listed last | 37/42 (88%) | 21% |

The constant did not move. It is a property of the model, not the ordering. Worth the five
minutes: "the ordering dominates" and "the model cannot make the distinction" have completely
different fixes, and only one of them is free.

**A prediction made before the run was also wrong, and the way it was wrong matters.** The
prompt has seven slots and none of them says whether the material is *established* or whether
the learner has *succeeded on this concept before* — which are precisely the signals
separating `careless` from `overconfidence`, and `recall` from never having known it. The
expectation was that those two pairs would dominate the confusions. They do not appear at
all: the model does not confuse `careless` with `overconfidence`, it declines to use either
word. The contract gap is real and it is **not the binding constraint**, and a session spent
adding fields to the prompt would have moved nothing.

**What this settles.** Option (1) or (3) from the M2 entry above, not prompt work. Nothing in
the wording is the lever when the output is a constant, and the 0.80 bar is not 18% away from
being met by tuning. `MistakeHeuristic` is therefore the shipped classifier in practice, not
a fallback — and it is built to answer `nil` for `conceptual`, `procedural` and `misread`
rather than guess, which is the opposite failure mode to the model's and the safer one:
patterns cluster on category, so a fabricated label does not merely fail to help, it
manufactures a pattern that is not there.

**Still unmeasured:** whether a 14B local model or a free-tier cloud model clears the bar.
The eval is now large enough to tell the difference between competence and a constant, which
the 10-case set was not.

### R8 — Ollama dependency is fragile · L3 × I3 = **9**

An external process the user installs and updates independently. Model names change,
`ollama serve` isn't always running, updates change API behaviour.

**Mitigation:** health checks every 60 s; automatic routing around it; a clear Settings
status; LM Studio works through the same OpenAI-compatible adapter as an alternative.

**Raised in importance by D2.** Under a paid configuration, losing Ollama meant paying a
little more. Under zero spend it means losing the unlimited tier entirely and falling back
onto scarce free-tier quota. Ollama running is now close to a hard requirement for a normal
day's use — worth a launch-time check with a clear message rather than silent degradation.

### R9 — PDF extraction is a swamp · L5 × I2 = **10**

Two-column academic papers, scanned books, mathematical notation, tables, ligatures, figure
captions interleaved with body text. Every corpus has its own pathologies.

**Mitigation:** accept imperfection. Extraction feeds *retrieval*, where 85% accuracy is
fine — you're finding a passage, not reproducing a document. Original PDFs are always
viewable, so the user can read the real thing. **Don't gold-plate this.** Budget one week in
M7 and stop, regardless of how imperfect it is.

### R10 — SwiftUI performance on the graph and long lists · L3 × I3 = **9**

Known cliffs. **Mitigation:** `Canvas`-based graph rendering with precomputed layout,
`LazyVStack` with stable ids, pre-parsed cached markdown, and an explicit budget with
Instruments verification per milestone ([13 § 5](13-performance.md#5-swiftui)).

### R11 — Provider API drift · L4 × I2 = **8**

Models get deprecated, pricing changes, response formats shift.

**Mitigation:** a single adapter protocol; model config in the database, not in code;
`ai_call` records model and prompt version so post-swap regressions are diagnosable; health
checks surface dead model ids; the eval harness re-run quarterly.

### ~~R12 — Cost overrun~~ · **eliminated by D2**

Nothing can be spent. The `$0.00` ceiling is enforced at the transport layer beside the
private-data egress gate, so a paid model is unreachable by construction rather than merely
deprioritised ([10 § 5](10-model-routing.md#5-routing-algorithm)).

**Replaced by R15 (free-tier volatility) and R16 (training-data exposure)**, which are the
risks that a zero-spend configuration trades cost risk for.

### R13 — Generated code execution · L2 × I5 = **10**

`sandbox-exec` is deprecated and not a security boundary Apple guarantees.

**Mitigation:** defence in depth ([14 § 7](14-security.md#7-executing-generated-code)) —
separate process, no network, no filesystem writes outside a temp dir, rlimits, wall-clock
kill, allowlisted runtimes, no shell ever. Container-based execution offered when Docker or
Apple `container` is available. **Residual risk accepted and stated**, because this is a
personal app; it would not be acceptable in distributed software.

### R14 — Multi-device sync corrupts FSRS state · L2 × I5 = **10**

Only if sync is built. Reviewing the same card on two devices before sync, merged naively,
discards a real review and corrupts the scheduling model.

**Mitigation:** deferred entirely; when built, sync the immutable `review` log and *derive*
card state, never merge derived state
([11 § 8](11-offline-and-sync.md#8-multi-device-sync-deferred)).

---

## 4. Weaknesses in this design (self-critique)

Things I'd expect a good reviewer to push back on.

### W1 — The event journal is a bet

It costs schema complexity, write amplification, and ~80 MB over five years, and pays off only
if you later want metrics you didn't anticipate. If you never do, it's overhead.

**Defence:** it's cheap (~20 MB/year), it's the thing that makes multi-device sync tractable
later, and the "five-year test" is the explicit premise of the project. I'd make this bet
again. But it *is* a bet.

### W2 — Elo is not the right psychometric model, just the practical one

Proper adaptive assessment uses IRT (2PL/3PL) with Bayesian ability estimation. Elo is a
crude approximation that ignores item discrimination and guessing.

**Defence:** Elo needs ~10 attempts to be useful; IRT needs hundreds of responses *per item*
across *many* learners to calibrate, which single-user data can never provide. Elo is the
correct choice at n=1. **The weakness is real and unavoidable**, and mastery scores will be
noisier than they look. Mitigated by showing `theta_se` as a band and suppressing display
below 8 attempts.

### W3 — Mastery's four-component weighting is arbitrary

`0.45 · θ + 0.30 · retention + 0.15 · coverage + 0.10 · recency`. Those weights are
judgement, not derivation. A different set would produce different recommendations.

**Defence:** the components are shown individually, so the composite is a convenience rather
than an authority. The weights are configurable. But anyone expecting a principled derivation
should know there isn't one.

### W4 — "One app teaches everything" works much better for some domains than others

Programming and DSA: excellent — objective answers, executable verification, abundant
training data in the models.
Mathematics: good for practice, weak for verification (generated proofs are hard to check).
Languages: poor — needs audio, conversation, and spaced-repetition tuned for vocabulary,
which is a different system.
Electronics: poor — needs circuit simulation and physical practice.

**Defence:** the concept-graph model is genuinely domain-general; the *item generation and
verification* layers are not. **Realistic expectation:** this app will be very good for
programming-adjacent skills and mediocre for the rest. Build for the domain you'll actually
use it on. This is the strongest argument for answering Open Decision #3 before M4.

### W5 — The 85%-target-success band is a simplification

The "desirable difficulty" literature supports a success rate somewhere in the 80–90% range
for optimal learning rate, but the true optimum varies by task type, by learner, and by
whether the goal is speed or retention.

**Defence:** it's a defensible default and it's configurable. But it's presented in the UI
with more confidence than the evidence strictly warrants.

### W6 — No solution for "actually building things"

The app optimises deliberate practice on decomposable skills. It has no answer for project
work, which is where most real skill consolidates. It will happily tell you your DSA mastery
is 84% while you've never shipped anything.

**Defence:** out of scope, and stated as such in [00-vision.md](00-vision.md#what-praxis-is-not).
But it's a genuine limitation: the metric the app optimises is not the thing you actually
want.

### W7 — Verification cannot catch correlated errors

Two models from similar training distributions agreeing on a wrong answer is a real,
un-mitigated failure mode. `user_confirmed` is the escape hatch and it depends on you
actually reviewing.

### W8 — The learner model has a feedback-loop problem

Traits shape prompts, prompts shape experience, experience produces evidence for the traits.
Mitigated by 10% ε-greedy exploration
([09 § 4](09-prompt-architecture.md#blockslearner_cardv1md)), which is the right structure —
but 10% is a guess, and whether it's enough to escape a converged local optimum is untested.

### W9 — Zero automated test coverage of the UI layer

Six XCUITests over ~20 screens. A visual or layout regression ships unless noticed manually.

**Defence:** correct trade-off for a solo project where the developer is the only user and
uses it daily. But it *is* a gap, not an oversight.

### W10 — These documents will drift from the code

The most common fate of a 20-document design set is that it becomes archaeology by month
three.

**Mitigation:** M10 includes a documentation refresh, and the ADR log
([19](19-decision-log.md)) is the part that should be maintained continuously — decisions
change less often than implementations. **Realistic expectation:** the ADRs and the data
model stay current; the wireframes will not.

---

## 5. Improvements to consider (beyond the brief)

Ideas that would add real value, ranked by value-per-effort. All are post-v1.

| | Idea | Why | Effort |
|---|---|---|---|
| 1 | **Retrieval-practice-first sessions** — open a session by testing yesterday's material before any new content | The single best-supported finding in learning science, and it's nearly free to implement | 2 d |
| 2 | **"Explain it back"** — after a concept, you write the explanation and it's graded against a rubric | The generation effect + self-explanation are two of the strongest known effects; also produces excellent mistake data | 4 d |
| 3 | **Pre-questions** — ask about material *before* teaching it | Improves subsequent encoding even when answered wrong. Trivial to add to the session template | 1 d |
| 4 | **Confidence-weighted scoring** — high-confidence errors weighted more heavily in mastery | Confidently-wrong is a different problem than uncertainly-wrong and should be treated as such | 2 d |
| 5 | **Desirable-difficulty knob** — let the user choose the target band (70% for grinding, 90% for a bad day) | Puts a research-backed dial in the user's hands | 1 d |
| 6 | **Spaced *concept* review, not just cards** — schedule whole-concept re-engagement, not just flashcards | Cards test facts; concepts need re-derivation. Distinct schedule, distinct value | 5 d |
| 7 | **Interference detection** — flag concept pairs you systematically confuse and drill them *together* | Discrimination training is far more effective than drilling each alone. The mistake data makes this detectable | 4 d |
| 8 | **Session autopsy** — replay a session showing time, difficulty, and accuracy per item | Reveals pacing problems no aggregate metric shows | 3 d |
| 9 | **"Teach me the hard way" mode** — no hints, no multiple choice, generation only | Recognition ≠ recall, and MCQs measure recognition | 2 d |
| 10 | **Calibration training** — explicit confidence-prediction exercises with feedback | Metacognitive accuracy is itself trainable and it's the skill that makes self-directed learning work | 3 d |

**#1, #3, and #5 total four days and are the highest-leverage additions in this table.** If
any post-MVP work happens, it should be those.

---

## 6. Decisions made (11 August 2026)

Four questions gated M0. All four are answered and the documents reflect them.

| | Decision | What changed |
|---|---|---|
| **D1 Devices** | **One Mac only** | Sync closed, not deferred. ~4 weeks saved and R14 eliminated. Encrypted portable backups cover new-machine and disk failure. `uuid` columns stay, so nothing is foreclosed |
| **D2 Budget** | **Local or free models only — $0** | T3 removed. Routing became quota-driven; `CostLedger` → `QuotaLedger`; a `$0.00` transport-layer gate makes paid calls structurally impossible. Introduces R15–R17 below |
| **D3 First skill** | **DSA / programming** | Code editor + sandboxed runner moved from post-v1 into **M4**. `executed` becomes the primary verification tier. M4: 3 → 4 weeks; MVP: 12 → 14 weeks. Codeforces import promoted to top of M11 |
| **D4 Min macOS** | **macOS 26.0**, must survive future OS releases | Forward compatibility became a hard requirement with its own NFRs (`NFR-PLT-05…11`) and an annual OS-beta pass. Introduces R18 below |

### New risks introduced by these decisions

#### R15 — Free-tier terms, limits, and availability change without notice · L4 × I3 = **12**

Free tiers are a business decision by someone else. Limits get cut, models get retired, tiers
get closed. This is now a dependency for item generation and verification — the two things
that keep the mastery model honest.

**Mitigation:** two or three providers configured for headroom; health checks with automatic
in-tier fallback; a `terms_checked_at` date per provider with a Diagnostics warning after 180
days; and — the real backstop — **every T2 capability has a working T1 or T0 rung**
([10 § 6](10-model-routing.md#6-degradation-ladder)). If every free tier vanished tomorrow the
app would degrade, not break.

#### R16 — Free-tier providers may train on your study data · L4 × I3 = **12**

The genuine cost of $0. Paid tiers usually exclude API data from training by contract; free
tiers often don't. Your questions, answers, mistakes, and retrieved passages from non-private
documents may be readable by the provider.

**Mitigation:** a `trains_on_data` flag per provider surfaced in Settings and the egress log;
private documents never leave the device (unchanged gate, now doing more work); a one-switch
**local-only mode**, available globally and per skill; and a default posture that treats
anything sent to a training-enabled free tier as public
([10 § 8](10-model-routing.md#8-the-privacy-cost-of-free-tiers)).

**This is a real regression against the paid design and it is not fully mitigable.** It is
the trade that was chosen, stated plainly.

#### R17 — Concept-graph quality drops without a frontier model · L3 × I3 = **9**

`GenerateConceptGraph` was the one capability that genuinely wanted T3. There is no free
frontier tier.

**Mitigation:** it runs once per skill; the graph is reviewed and edited before anything is
persisted; 12 seed graphs cover common domains; regeneration preserves user edits.
**Expect ~10 minutes of editing per generated graph.** For DSA specifically this is mild —
the concept structure of DSA is well-represented in every model's training data.

#### R18 — A future macOS release breaks the app · L3 × I4 = **12**

Targeting the newest OS on an always-current machine means an OS upgrade can break things
with no fallback to an older build.

**Mitigation:** the forward-compatibility rules are now testable requirements, not good
intentions — no private API, no version-number branching, no undocumented layout metrics,
`@unknown default` everywhere, no deprecated API at milestone close, semantic colours only
([ADR-002](19-decision-log.md#adr-002-deployment-target-macos-260-with-forward-compatibility-as-a-requirement)).
Plus a scheduled **annual beta pass** (`NFR-PLT-10`): first public beta, full preflight, six
UI flows, fix before the OS ships. ~1 day each September.

### Risks removed or reduced

- **R14 (sync corrupts FSRS state)** — eliminated. Sync isn't being built.
- **R12 (cost overrun)** — eliminated. The ceiling is $0 and enforced structurally.
- **R7 (local model quality)** — **raised from 12 to 15.** Under zero spend the local tier is
  load-bearing for grading, classification, tagging, cards, the weekly narrative, and every
  degraded rung. If Qwen3 8B underperforms, there is no paid escape hatch — the answer is a
  bigger local model (14B) or accepting the degradation. Worth running the
  `classify_mistake` eval early in M2 rather than late.
- **W4 (domain fit)** — largely resolved by choosing DSA. This is the domain the design
  serves best.

---

## 7. What I'd change about the brief

Four suggestions, offered as a colleague's opinion rather than as a change to what's been
specified. The plan above builds what was asked for regardless.

1. **Drop "Languages" and "Electronics" from v1.** They need fundamentally different
   machinery (audio/conversation; circuit simulation) and including them dilutes the design
   for the domains that will actually be used. Keep custom domains — someone can always add
   them; just don't design for them.

2. **Reconsider "unconventional strategies used by top performers."** The evidence-based core
   — retrieval practice, spacing, interleaving, desirable difficulty, elaboration — is
   already unconventional relative to how most people study, and it's the part that actually
   works. Adding a layer of folklore on top would weaken the strongest thing about this
   design.

3. **The 30-day plan should be a suggestion surface, not a commitment device.** Plans decay
   within a week of contact with reality; a plan that shows you as "behind" is a plan that
   makes you stop opening the app. The design treats it as re-planned weekly from actuals for
   this reason, but it's worth being explicit that this is a deliberate softening of what the
   brief implies.

4. **Consider building M0–M5 and stopping for a full month.** Not as a schedule tactic —
   as a genuine test of whether the remaining 15 weeks are worth building. The answer might
   be no, and finding that out after 14 weeks instead of 29 is worth a great deal.
