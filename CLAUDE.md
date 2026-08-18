# Praxis — working context

Personal AI learning OS for macOS. Single user, local-first, zero AI spend.
Full design in [`docs/`](docs/) — **read only the section you need**, not the whole set.
Settled decisions live in [`docs/19-decision-log.md`](docs/19-decision-log.md); don't
re-litigate them, and don't re-derive rationale that's already written down.

## Current state

**M6 — Mistakes & learner model: domain and persistence done. M5's code is complete; its
acceptance is not.** See [`docs/16-roadmap-and-milestones.md`](docs/16-roadmap-and-milestones.md).
Schema for M6 is **v007** — the `v005` in `docs/16` is stale, the same off-by-two error M5
had.

M6 shipped so far, all pure `LearningCore`: `MistakeCategory` (the closed `FR-MIS-02`
taxonomy) · `Mistake`/`MistakePattern` · `TrendDetector` (the `FR-MIS-06` sample guard) ·
`PatternClusterer` (similarity **and** taxonomy agreement) · `RemediationPolicy` (drill vs
re-teach) · `LearnerTrait` + `LearnerModelPolicy` (decay, injection budget, 10% exploration).
27 tests.

Also shipped: schema **`v007`** (mistake, mistake_pattern, learner_trait, trait_evidence)
and `MistakeRepository`. 20 tests, four of them mutation-verified. Plus `MistakeHeuristic`,
`MistakeClassifier`, and the eval set at **203 cases** — 18 tests.

The eval harness now reports **macro** agreement (the mean of per-category recalls), not
accuracy, and prints a confusion matrix and a warning when over half of all answers are one
label. On a conceptual-heavy set the constant-answer behaviour below would have scored well
under micro accuracy, which would have been measuring the class balance.

**M6 is complete.** Trait injection landed last, and building it surfaced that "inject
traits into prompts" was only half the answer: `comfortable_session_length` and `peak_hours`
are facts about *when and how long* to study, and putting them in front of a question
generator spends context it cannot use.

So `LearnerTrait.use` decides where a belief may act — `.prompt`, `.schedule`, or `.none` —
and `forInjection` filters on it before confidence. **A key earns a use only once something
consumes it**, because the label is shown to the learner: a belief claiming to change
something while nothing reads it is a worse lie than one claiming nothing.
`comfortable_session_length` is read by `SessionStore.offeredMinutes` (clamped 10–60, so a
wrong belief is embarrassing rather than harmful); pedagogy keys render into
`generate_session_items`; `peak_hours` and `accuracy_falls_late_in_a_session` are measured,
shown, and consumed by nothing yet, and say so.

**`recentMistakes` was also never passed.** The prompt's THEY GET WRONG block has had a slot
since M4 and no source, so it rendered "(nothing recorded yet)" on every batch ever
generated. Wired at the same time.

**`TraitExtractor` is the trait producer** (`FR-LMD-01`), called from
`SessionStore.onSessionCompleted`. It proposes three beliefs — comfortable session length,
peak hours, and whether accuracy falls late in a session — each with the arithmetic it was
drawn from as its evidence row, because `upsertTrait` will not store a belief without one.

**It refuses far more often than it concludes**, and the thresholds are the point: 8 sessions
or 20 attempts a side, and a 10-point accuracy gap. With one user small samples are normal
for months, and S11 shows every belief the app holds — a confident row built on four sessions
damages the thing that screen exists to establish. Confidence moves through
`LearnerModelPolicy.reinforced` rather than being assigned, so a new belief starts at 0.3 and
has to earn its way up. **A belief the learner edited is never overwritten**, the same rule
`FR-MIS-08` applies to mistake categories.

**The vectoriser is built and clustering runs** (`LexicalVectoriser`, ADR-024). Two things
about it are load-bearing:

**`M6FlowLiveTests` runs the whole flow against the real model** and is how the clustering
bug below was found:

```bash
PRAXIS_RUN_FLOW=1 swift test --package-path Packages/PraxisKit --filter M6FlowLiveTests
```

Last run: **3/8 agreement** with a human reading, six of eight answers `conceptual` — the
constant-answer behaviour the 203-case eval measured, reproduced end to end. Clustering
correctly produces **no patterns** from eight genuinely different mistakes.

**Clustering must pass `weights` fitted to the corpus.** The prompt asks for summaries as
"treated X as if it were Y" and the model complies literally, so every real summary shares
that boilerplate — unweighted, 11 of 28 unrelated pairs cleared the threshold and five
clustered into one meaningless pattern. IDF fitted to the corpus takes those 28 pairs to a
maximum of 0.152 while a genuine pair still scores 0.865. The discount **scales with corpus
size**: with two summaries every shared term is in both, so full IDF crushes the words that
make a pair a pair.

- **The threshold is 0.35, derived rather than chosen.** Same-idea pairs measure 0.196–0.654,
  different-idea pairs in the same category 0.030–0.270; the ranges overlap, so 0.35 sits at
  the midpoint of the one clear gap (0.270→0.435). Inheriting `PatternClusterer`'s 0.82 would
  have produced zero clusters and no error — a test pins the gap on both sides.
- **Heuristic-classified mistakes are never clustered.** Their summaries describe how an
  answer was given, not what was misunderstood, and two for unrelated mistakes score
  0.785–1.000 against each other. Clustering them would collapse everything no model read
  into one fabricated pattern, which on this machine is most mistakes.

Clustering re-runs over the **whole** clusterable set, not the unassigned remainder — the
latter meant a pattern could never grow past its first two members. Pattern uuids are keyed
on the earliest member for that reason.

**S11 Learner Model is built** (`FeatureLearnerModel`, target 29) and is the first caller
`LearnerModelPolicy` has ever had. Two departures from the wireframe, both deliberate:

- **Grouped by what a belief is *doing***, not what it is about. The wireframe's HOW YOU
  LEARN / WHEN YOU'RE SHARP / PATTERNS needs a semantic taxonomy the domain does not have —
  a trait is a key, a value and a confidence. Strong-enough-to-act-on / held-but-not-acted-on
  / fading is derived from the policy instead, and answers the question the trust contract
  actually raises: *which of these is acting on me?*
- **Confidence is shown decayed, not stored** (`FR-LMD-04`). A trust contract whose numbers
  disagree with the app's behaviour is not one.

**The banner is conditional and that is load-bearing.** The wireframe reads "Everything here
is editable and deletable. It shapes how I teach." Nothing injects traits into prompts, so
the second sentence sat directly above a caveat saying none of it reaches the model. Editable
and deletable is true in both states; shaping teaching is not.

**Nothing writes `learner_trait` rows yet**, so S11 is empty in normal use — the same shape
as S09 being unreachable without the vectoriser.

**S08 Mistakes is built** (`FeatureMistakes`, target 28), with `MistakeStore` behind it and a
`RootView` branch. Its whole design problem is that most of what it shows is uncertain, so
two counts are computed that the wireframe never mentions: how many rows rest on timing
alone, and **how many wrong answers produced no row at all**. The classifier declines rather
than guessing, so the ledger is systematically shorter than the list of wrong answers — a
screen that did not say so would read as a complete record of your errors while being a
partial one. Both caveats sit above the fold; burying them under a scroll defeats saying them.

**S09 Pattern Detail is built**, and it is the first thing in the app that has ever called
`RemediationPolicy` — the policy shipped with the M6 domain and nothing consumed it. Its
organising question is *what should I do about this*, not *what is this*, so the remedy is
first and the instances last. The distinction that earns the screen is drill versus
re-teach: drilling a conceptual gap produces more evidence of the misunderstanding, so those
patterns say "more questions won't fix this one" and offer a re-teach instead. Doing nothing
is a third real answer and renders with no button at all.

**Until the vectoriser lands, S09 is unreachable in normal use** — nothing produces patterns,
so S08's list is always empty and there is nothing to open. The screen handles a missing
pattern as a genuine state rather than a defensive branch.

**One gap, stated rather than papered over:** deleting the `case .mistakes:` branch from
`RootView` fails no test. The store→model path is covered and the last hop is not —
`detail(for:)` is private and `FeatureScreensTests` cannot import `AppShell`. Verified by
inspection only, and it is the same class of bug this repo has shipped four times.

**Two rules in `MistakeRepository` are not in the schema, because SQLite cannot express
either.** `FR-MIS-08` (a learner's recategorisation is sticky) needs the row's current
state; `FR-LMD-02` (no unsourced beliefs) only holds at end-of-transaction, and `docs/04
§4.8` claiming a trigger enforces it is wrong — an `AFTER INSERT` trigger on `learner_trait`
fires before any evidence row can reference the trait's own id, so it would reject every
insert. `upsertTrait` takes evidence as a non-optional argument instead, and the test
asserts over the *table* so a second writer is caught too.

**Clustering is settled and the vectoriser is not built ([ADR-024](docs/19-decision-log.md)).**
`NLEmbedding` is on-device and free and **cannot be used at the configured threshold**:
measured, it puts two phrasings of the same misunderstanding at 0.559 and an unrelated
mistake at 0.441, both far below `PatternClusterer`'s 0.82. Wiring it in yields zero patterns
and no error. Ollama's `/api/embed` needs a model that is not pulled. So clustering runs on
lexical similarity plus the taxonomy conjunction — and **when a real embedding arrives, the
0.82 threshold must be re-measured against its distribution, never inherited.**

**`classify_mistake` is built, measured at 203 cases, and the local tier does not merely
fail the bar — it answers a constant.** `qwen3:8b` scores **18% macro** with 203/203 schema
validity. 192 of 203 answers were `conceptual`; only three of the seven labels were ever
emitted and `misread` and `overconfidence` never appeared at all. The 100% recall on
`conceptual` is the shape of the failure, not competence.

The cheap explanation was tested and refuted: `classify_mistake_reordered.md` (kept as the
control, not a candidate) puts `conceptual` last, and the constant did not move — 88% still
`conceptual`. **Not positional bias, and not a prompt problem.** Do not spend a session on
wording; `docs/17 § R7` has the numbers and the two remaining options.

So `MistakeHeuristic` is the classifier in practice. It reads timing and confidence only, and
it **returns `nil` for `conceptual`, `procedural` and `misread`** rather than guess — those
three differ only in what the answer says, and a fabricated category does not fail quietly:
patterns cluster *on category*, so a wrong label manufactures a pattern that is not there.
`MistakeClassifier` throws `notClassifiable` rather than defaulting, and writes no row.

**`MistakeCoordinator` is the one production caller**, wired at `SessionStore.onWrongAnswer`
and registered at launch. Queued after the attempt is durable, worked at maintenance
priority, never in the answer path — a 6.6 s p50 between answering and seeing the explanation
would make the loop feel broken. `SessionRepository.mistakeSignals` supplies what the
heuristic cannot see for itself, and **the median is the learner's own, per item kind**: a
global constant would call a slow, careful person confused on every item.

Unwiring `onWrongAnswer` fails four tests in `MistakeClassificationTests`. That is the point
of the suite — the capability is unit-tested elsewhere, and what nothing else covered was
that answering wrong causes any of it to run.

**A drain bug was found here and it was also live in `VerificationCoordinator`.** Guarding on
`drainTask == nil || isCancelled` never becomes true again after a drain completes normally,
so every later call returned immediately and the queue stopped being worked. Verification
enqueues on every generated batch, so only the first batch of a session was ever verified.
Both now clear the handle when the drain finishes.

### Screens can be looked at now, and the first look found a bug

`PRAXIS_SNAPSHOT=1 swift test --package-path Packages/PraxisKit --filter ScreenSnapshot`
renders S01, S02 and S07 to `.snapshots/` in both appearances, through the real AppKit draw
path — no window server, no running app, no screen-recording permission. **This is the first
time any screen in this project has been seen.**

**Use `NSHostingView`, not `ImageRenderer`.** Measured: `ImageRenderer` rasterises shapes and
text correctly and renders `ScrollView` content as *nothing*, and every screen here wraps its
body in one. The first version produced six plausible 47 KB PNGs that were blank white. The
`isUniform` guard caught it and compares **every channel including alpha** — black text on a
transparent ground premultiplies to (0,0,0), the same value as the ground, so an RGB-only
check calls rendered text blank.

What it found immediately: **the distractor rationale was generated, stored, loaded, given a
view, and never shown** — `SessionStore` passed `chosenRationale: nil`. The prompt calls that
line the place where most of the teaching in a practice question happens. Fixed, shown only
on a wrong pick, mutation-tested. The M4 lesson a fourth time.

Still unlooked-at: S03, S04, S05, S15, S19, S14, S17 — add fixtures to
`ScreenSnapshotTests` and they render.

**⚠️ These images cannot show emphasis, and one earlier finding was wrong because of it.**
AppKit draws controls inactive unless the *application* is active, and a test runner never
is — so `.borderedProminent` renders as a grey pill. Overriding `NSWindow.isKeyWindow` was
tried and does not change it; activating the app would steal focus to take a screenshot.
**The earlier note that "on S01 the primary action is visually weaker than the secondary
ones" was an artifact of this harness** — `Start` is `.borderedProminent` at
`.controlSize(.large)`. Layout, wording, truncation, contrast and dark mode are faithful;
accent tint is not.

**A design note that does survive:** the skill name never appears on S01's card — with more
than one skill you cannot tell what you are about to study.

**M5's code is complete** — every roadmap bullet shipped. Schema for M5 was **v006**.

M5 shipped so far: `FSRS` (FSRS-6, ported from the reference implementation) · `ReviewQueue`
(daily cap, backlog spread forward with a reserved share for on-schedule cards, leech
routing, unclamped forecast) · schema `v006` (card, review) · `CardRepository` ·
`CardGenerator` + `generate_cards` · `ReviewStore` · S07 Review · `dueConcepts` wired into
`SessionPlanner` · a review card on Today · the `user_confirmed`/`rejected` path in S02 ·
the card approval queue in the recap · `verify_item` + `VerificationCoordinator` ·
`FSRSOptimizer` behind the 1,000-review gate. **M5's roadmap bullets are all shipped.**

**The optimiser judges itself on held-out reviews, not on what it fitted.** A threshold on
training loss cannot work here and the measurement says why: fitting a learner who already
matches the defaults produced apparent gains of up to **0.28%** from noise alone, while a
genuinely different learner's *entire achievable* gain was **0.53%** — log loss is dominated
by the irreducible randomness of whether someone recalls a card, so even a perfect model
moves it barely at all. Those numbers are too close for any threshold to separate honestly.
Splitting by recency and scoring on unseen reviews separates them cleanly.

**FSRS is validated against the published vectors**, not against itself — the canonical
interval sequence, stability/difficulty to 1e-4, the learning and relearning ladders, the
stability floor, the interval cap.

**Two suites were mutation-tested rather than trusted, and both were wrong first time.**
Perturbing `w[8]` by 0.0008 fails 4 vectors; disabling the same-day stability branch fails 6.
But swapping banker's rounding for Swift's default failed **none** — so a test now pins it.
Worse, `ReviewIntegrationTests` passed with `dueConcepts` *unwired from `SessionStore`*,
because the helper rebuilt the plan itself instead of reading the store's. It was checking
that `SessionPlanner` and `ReviewQueue` agree, which was never in doubt. `SessionStore.lastPlan`
exists so the assertions read what the app actually planned; unwiring now fails the suite
rather than one test.

**Verified:** 624 tests. Crash harness green at 200 iterations against v006 (256,489 durable
writes, zero corruption, zero lost writes).

### M5 acceptance: where each criterion actually stands

M5's done-when is *"the MVP acceptance criteria in [PRD § 5](docs/01-prd.md) all pass on real
usage"*. **Criterion 4 needs `ClassifyMistake` and the `mistake` table, which are M6** — so
as written, M5 cannot close before M6 ships. That is a roadmap inconsistency, not a gap in
the work; treat M5's real bar as the other nine.

| # | criterion | state |
|---|---|---|
| 1 | skill added, diagnosed < 10 min, DAG you agree with | **needs you** — flow works; graph coverage measured at 15% (`docs/17 § R3`) |
| 2 | Start launches in < 1 s with items available | **partial** — instant on a warm pool; a cold pool blocks on generation for minutes |
| 3 | ≥ 15 items in 25 min, 75–90% correct | **planner meets 15** (21 now, pinned by a test); the pool cannot serve them, and accuracy needs you |
| 4 | wrong answer → mistake record + classification | **M6** |
| 5 | tomorrow's Today shows FSRS reviews, counts sane | **met in test** — reviewed today, clock advanced a day, only the failed cards return |
| 6 | quit mid-session and restore exactly | **met** — resume tested three ways, crash harness green at 200 iterations |
| 7 | airplane mode: session from pre-provisioned items | **met in test** — asserted with *no provider configured at all*, stricter than airplane mode |
| 8 | $0 spend for a week, quota never exhausted first | **met by construction** — the zero-spend gate is in the transport layer ([ADR-021](docs/19-decision-log.md)) |
| 9 | `⌘Z` undoes every destructive action | **met** — `UndoCoordinator`, 9 tests |
| 10 | `PRAGMA integrity_check` ok after the crash harness | **met** — verified against the live store |

The two that block everything else are the same two as at the start of M5, and neither is
code: **no screen has been looked at**, and **no session has been run long enough to judge**.

### The mastery blocker, found by the first real session — and closed

**A real session recorded six attempts and moved mastery not at all.** `concept_mastery` had
zero rows and θ sat at 1200 throughout. Nothing was broken: generated MCQs are `unverified`,
`FR-ITM-05` correctly refuses to let those move mastery, and there was no way for an MCQ to
leave `unverified`.

**The design already answered it** — [`docs/08 § 7`](docs/08-ai-architecture.md) specifies the
ladder, and `verifyItem` in the capability registry floors at `freeCloud` with
`whenDegraded: .defer_` and the comment *"two models from the same family agreeing is not
verification"*. So on a local-only setup `verify_item` defers forever **by design**, and the
specified route is the one that outranks everything anyway: the learner's own verdict.

S02's feedback now asks *"was this question fair and correctly marked?"* on unverified items
only, after the explanation. Yes → `user_confirmed`, no → `rejected` and never selected again.
Confirming does **not** re-score the attempt that prompted it — that attempt is already
durable and rewriting history on a later click would make the learner model depend on when
the user got round to voting.

**The AI half now exists too.** `ItemAnswerVerifier` sits the question **blind** — the
verifier is never shown the recorded key, because a model shown the key agrees with it and
verification becomes an expensive way of confirming the generator. Disagreement is rejection,
not a tie-break; a named flaw rejects *even when the answer agrees*, because an ambiguous item
will mark a learner wrong for being right; and confident agreement is required, since a model
that picked the right option while unsure has confirmed nothing.

It is **unreachable on this machine and that is correct** — `verifyItem` floors at
`freeCloud` and defers, so with only Ollama configured it throws `noModelConfigured` rather
than letting `qwen3:8b` mark its own homework. A test pins that. Add a free-tier cloud key
and `cross_model` starts working; until then, hand confirmation is the only route.

`VerificationCoordinator` runs it as the background job `docs/08 § 7` asks for: queued after
generation, worked at maintenance priority, never blocking a session. It also gives
`AIJobQueue` its **first registered handler** — until now the queue had none at all, and
`drain` marks a job *dead* when no handler exists for its capability, so an unregistered
queue does not merely fail to do work, it destroys it.

**A test-harness trap worth knowing about.** `AppEnvironment` resolves bundled prompts from
`Bundle.main`, which under a test runner is the runner — so every AppShell test that reaches
a capability fails while *loading the prompt* rather than doing the thing under test. Three
assertions in `VerificationJobTests` passed for exactly that reason before the harness
started copying `prompts/capabilities` into the environment's override directory. If an
AppShell test involving a model passes suspiciously early, check this first.

**Card approval lives in the recap** (`UF-04`), not on a screen of its own: that is the one
moment the material is fresh enough to judge a card in a second, and a separate inbox is a
separate thing to remember to visit. Generation is fire-and-forget so the recap is not
blocked on two minutes of local inference — it renders immediately, says cards are being
written, and fills them in when they arrive. `SessionStore.awaitCardGeneration()` exists for
tests only, precisely because the app never waits.

### ⚠️ What the first dogfooding attempt found, before anyone sat down

**A real session was two concept summaries and a recap. Zero questions, zero attempts.**
Three independent causes, all invisible to a green 497-test suite:

1. **`SessionItemGenerator` had no production caller.** Nothing filled the item pool, ever.
   `SessionLoopTests` seeds its own items, so it passed. *The M4 lesson, a third time.*
2. **The app bundle shipped no prompts at all.** `project.yml` never copied `prompts/` into
   `Contents/Resources`, so every AI capability would have failed at `prompts.render(...)`
   in the built app while passing in tests, which read them from the repository.
3. **~1 batch in 3 came back unparseable** from `qwen3:8b` (n=6), and
   `GenerateSessionItems` passed no `repair:` closure — so a bad batch was a lost batch.

Also fixed: `focus_seconds` was wall-clock (`SessionPolicy.attention` had no callers, so
`FR-SES-05` was entirely unwired); free-text latency included the grader round trip, which is
a minute or two locally and lands in the field FSRS reuses as `duration_ms`; `dispute()`
re-graded an empty string; `resume()` dropped `recentConcepts`; and `ModelRouter` reported
*any* single-model failure as `quotaExhausted` — so a local model timing out told the user
their free-tier quota was used up.

**Two tools now exist for the dogfooding loop**, both in `HarnessCLI`:

```bash
harness plan --db PATH     # what the app would offer, and whether the pool can serve it
harness seed --db PATH     # a real DSA skill, items generated through the real capability
```

`plan` earned itself immediately: a hand-picked warm-up list was generating items for the
wrong concepts, because with no placement the frontier is only the graph's **roots**. `seed`
now asks `SessionPlanner` instead of guessing.

**M4 — Session engine + code: built, loop repaired, dogfooding in progress.**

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

1. **The acceptance criterion is a dogfooding run** — a real DSA session with accuracy in
   the 75–90% band. One has now happened; see item 4.
2. **No screen has ever been looked at**, in M3 or M4. Screen capture isn't available in the
   agent session. Every screen model is tested; no pixel is.
3. **Item variety — measured at n=12 batches, and it overturned my own conclusion.**
   `Tools/run-evals --capability generate_session_items --repeat 3` on `qwen3:8b`:

   | | measured | range |
   |---|---|---|
   | batches that parsed | **50%** | 6 unparseable, **0 transport failures** |
   | structurally sound | **100%** | — |
   | distinct stem openings | **37%** | 33–43% |
   | peak content overlap in a batch | **0.62** | 0.50–0.73 |
   | top-up yield given `avoid` | **74% new** | 50–100% |

   **The "`avoid` does not work at 8B" claim was wrong, and so was the design conclusion
   drawn from it.** That came from one top-up on Arrays returning 6-of-7 duplicates, and I
   wrote down "widening a pool means more concepts, not more batches per concept" on the
   strength of it. Across three measured top-ups the model returns 50–100% genuinely new
   questions. Deepening a concept by running more batches *does* work; Arrays was either an
   unlucky draw or genuinely saturated at eight items.

   **Variety is the real defect and it is consistent.** The openings are literally
   *"which of the following is a"* and *"which of the following is an"* — the same stem with
   an article changed. Two questions in a batch share two thirds of their meaningful words.
   Structure has never been the problem, and a grader checking structure would score these
   batches full marks.

   **A prompt revision fixed variety and was still not shipped** — `generate_session_items_v2`
   is kept unshipped as the record, with its numbers in its own header. Handing the model
   seven stem shapes took distinct openings from **37% to 97%**. Parse rate was *unaffected*
   (50% → 46%, noise), which is where I twice predicted the cost would land. The cost was
   **top-up yield: 74% → 14%**. The menu is exhaustible: on a top-up the model has already
   spent the seven shapes and is asked both to avoid its previous stems and to draw from a
   list it has used up, so it restates them. Top-ups are how a pool gets deep enough to run a
   session, so the trade is the wrong way round. Give the model a *rule* about repeated
   openings next time, not a *list* to consume.

   **The malformed JSON is not a context-window problem either.** That hypothesis predicted
   the parse rate would improve once `num_ctx` was sized properly; it did not, and every
   failure spent 1,300–1,600 output tokens with one at 3,961 — nowhere near any ceiling, and
   zero transport failures. The model writes broken JSON about half the time. The local
   salvage in `OutputValidator` plus the repair pass are what make generation usable.

4. **The acceptance run happened, at 4/6 = 67%** — below the 75–90% band, but n=6 is too few
   to read as a verdict, and three of the eight Arrays items test the same array-vs-linked-list
   fact, so the number is less informative than it looks.
5. **`ItemVerifier (live)` under CPU load — fixed.** Its sandboxed subprocess timed out
   while a local model was generating and the empty output read as a *wrong answer*, so a
   correct reference solution had its item **rejected permanently** because generation
   happened to be running. Two changes: the per-case ceiling floors at 5 s rather than 1 s,
   because it must cover interpreter *startup* on a loaded machine (a `python3` that idles in
   ~80 ms took over two seconds to reach its first line), and a timeout is now distinguished
   from a wrong answer. A partial timeout leaves the item `unverified` — nothing was learned
   — instead of rejecting it.

   `passed > 0` is the line: at least one case ran to completion, so the code halts and the
   others were unlucky. A reference solution with an infinite loop times out on every case
   however generous the ceiling and is still rejected, which is right. Verified by running
   the Execution suite at load average **14.4** with an eval saturating the machine: 46/46.
6. **The teaching budget now tracks what the app renders — fixed.** `learn` and `example`
   were fixed at 6 minutes, which is right for taught prose and wrong for the one-line
   `concept.summary` they actually show until the tutor capability exists. A 25-minute
   session planned 11 items, ~16 minutes of work, and finished in twelve. `teachingMinutes`
   defaults to 2 and **must go back to 6 when the tutor lands**. Measured against the real
   database: 25 minutes now plans 14 items and 24 minutes of segments.

   The default lives on `SessionPlanner` rather than at the call site so `harness plan` and
   the session cannot disagree — setting it in `SessionStore` first made the tool describe a
   different session from the one the app would run.
7. **`/usr/bin/python3` cannot run under the sandbox — fixed, and it had been latent since
   M4.** It is not Python: it is a stub that locates the real binary by shelling out to
   `xcrun`, and xcrun writes a cache into `DARWIN_USER_TEMP_DIR`, which the profile denies
   because the working directory is the only writable location. So it worked *only while
   that cache happened to be warm* and returned exit 72 with empty stdout when it was not.
   Empty stdout compared against expected output is a failed case — so a learner's correct
   code was marked wrong and generated coding items were rejected for it.

   The binary the shim would have found sits at a fixed path of its own, so `Runtime` now
   lists it directly and prefers Homebrew or `/usr/local` ahead of both. The shim stays last.
   `resolvedInterpreterIsSandboxable` asserts the property nobody was checking: the
   interpreter we resolve can run *inside* the confinement, not merely outside it. Restoring
   the old ordering fails it.

   Some of what I earlier blamed on CPU load was probably this — the signature is the same
   empty stdout, and the cache going stale is invisible.
8. **`swift` is installed everywhere and cannot run confined — now says so.** The driver
   needs a module cache and a frontend process outside the per-run working directory, which
   is the only writable location; both `/usr/bin/swift` and the resolved toolchain binary
   fail with `permissionDenied` against the profile. The app was offering it anyway —
   `Runtime.named("swift")` resolves, so S02c showed a Run button — and the only live test
   for it *skipped whenever swift was present*, which is every machine with Xcode.

   `Runtime.runsConfined` now separates "installed" from "usable here", `isAvailable` means
   both, and `CodeRunner` and `SessionStore` gate on it. Making swift actually work would
   mean widening the sandbox for a language the generator does not produce — a security
   trade for [`docs/14 § 7`](docs/14-security.md) to decide, not something to slip in.
9. **Reads are not confined in the sandbox** ([`docs/14 § 7`](docs/14-security.md) records
   why and what bounds it).
10. **The code editor is a plain `TextEditor`**, not the TextKit 2 bridge `docs/16` asks for.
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
# The dogfooding loop. HarnessCLI builds to
# Packages/PraxisKit/.build/arm64-apple-macosx/debug/HarnessCLI
DB=~/Library/Containers/com.sidhant.praxis/Data/Library/Application\ Support/Praxis/praxis.sqlite
harness plan --db "$DB"                 # what a session would contain, and if the pool serves it
harness seed --db "$DB" --count 7       # a real DSA skill + generated items (minutes per batch)
open -a "$(ls -d ~/Library/Developer/Xcode/DerivedData/Praxis-*/Build/Products/Debug/Praxis.app | head -1)"
```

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
