# 08 — AI Architecture

## 1. The core stance

**The model is not the tutor. The system is the tutor.**

A frontier model given a blank context is a well-read stranger. The same model given your
concept graph, your Elo estimates, your last 40 mistakes, your retention curves, and a
pedagogy policy is a tutor who knows you. Everything in this architecture exists to build
and deliver that context reliably and cheaply.

Consequences that follow from this stance:

- **Pedagogy lives in Swift, not in prompts.** What to study next, how hard, when to review,
  when to stop drilling — all deterministic functions in `LearningCore`. The model *explains,
  generates, and grades*. It does not *decide*.
- **The model never computes numbers the app can compute.** Mastery, intervals, trends,
  totals — all computed, then handed to the model as facts to narrate.
- **Every model output is a contract**, validated against a schema, with a defined repair and
  escalation path.
- **Model choice is configuration, not code.**

The failure mode this prevents: a system where the model is asked "what should the user study
next?" and confabulates an answer that contradicts the data on screen. That system is
impressive in a demo and unusable in month three.

---

## 2. The five layers

```
┌────────────────────────────────────────────────────────────────────────┐
│ 5. VERIFICATION      item execution · cross-model check · citation gate │
├────────────────────────────────────────────────────────────────────────┤
│ 4. CONTRACTS         JSON schema · repair pass · tier escalation        │
├────────────────────────────────────────────────────────────────────────┤
│ 3. CONTEXT ASSEMBLY  learner card · mastery · mistakes · RAG · budget   │
├────────────────────────────────────────────────────────────────────────┤
│ 2. ROUTING           capability → tier → provider → model (10-model-…)  │
├────────────────────────────────────────────────────────────────────────┤
│ 1. EXECUTION         durable queue · streaming · quota ledger · cache   │
└────────────────────────────────────────────────────────────────────────┘
```

---

## 3. The learner model

The most important data structure in the AI layer, and the one most commonly done badly.

**The bad version** (what most "AI that learns about you" systems do): keep a free-text blob
of "user preferences", stuff it into every prompt, let the model update it. This produces
untraceable, unfalsifiable, slowly-drifting beliefs that the user cannot inspect or correct.
After six months it contains contradictions and the user has no idea why the app thinks they
"prefer visual explanations".

**The version built here:** structured traits, each with a value, a confidence, an evidence
count, a source, and a decay. Backed by `learner_trait` + `trait_evidence`.

```
trait  prefers_concrete_before_abstract
       value       0.83
       confidence  0.78
       evidence_n  41
       source      observed
       evidence    41 sessions where a theory-first explanation was followed
                   within 30 s by "show code" (68% of such cases)
       decay       half-life 120 days without reinforcement
```

### 3.1 Trait taxonomy

| Group | Example keys | Derived from |
|---|---|---|
| **Learning style** | `prefers_concrete_before_abstract`, `analogies_help`, `wants_derivations`, `visual_aids_help` | which "explain differently" affordances get used, and what follows them |
| **Rhythm** | `peak_hours`, `optimal_session_minutes`, `attention_cliff_minutes`, `weekend_dropoff` | session start times × accuracy; accuracy vs minutes-into-session |
| **Calibration** | `overconfidence_bias`, `confidence_reliability` | `confidence_pre` vs `is_correct` |
| **Behaviour** | `rushes_session_end`, `skips_examples`, `abandons_when_stuck`, `hint_dependence` | latency and navigation patterns |
| **Domain posture** | `math_notation_comfort`, `code_first_learner` | per-skill accuracy differentials by item type |
| **Stated** | anything the user types into their profile or corrects | explicit, `confidence = 1.0`, never decays |

### 3.2 Update rule

```
On each qualifying observation:
    value'      = value + α · (observation − value)        α = 1 / (1 + evidence_n/10)
    evidence_n += 1
    confidence' = min(0.95, evidence_n / (evidence_n + 12))
    write trait_evidence row (delta, event_id, note)

Nightly:
    confidence *= 0.5 ^ (days_since_update / 120)          unless pinned
    if confidence < 0.15 for 30 days → move to "fading", stop injecting into prompts
```

Traits below the injection threshold (confidence ≥ 0.45) never reach a prompt. This keeps
the learner card small (~300 tokens) and keeps weak inferences from steering the tutor.

### 3.3 The trust contract

Every trait is visible, editable, and deletable on the Learner Model screen (S11), with its
evidence one click away. **Nothing about the user exists in a prompt that isn't on that
screen.** This is a hard rule, not a feature — it's what makes it reasonable to let a system
form beliefs about you at all.

---

## 4. Context assembly

The single highest-leverage piece of engineering in the AI layer. Same model, same question,
different context → completely different quality.

Priority-ordered, hard-budgeted. When the budget is exhausted, layers are dropped from the
bottom, never truncated mid-structure.

| # | Layer | Budget | Dropped when |
|---|---|---|---|
| 1 | System role + pedagogy policy | 600 | never |
| 2 | Task contract + output schema | 400 | never |
| 3 | Learner card (top traits ≥ 0.45 conf) | 300 | last |
| 4 | Concept state (mastery, prereqs, unlocks) | 250 | 5th |
| 5 | Recent mistakes on this concept (≤ 5) | 300 | 4th |
| 6 | Retrieved chunks (hybrid, reranked) | 1,500 | 3rd |
| 7 | Conversation tail | 1,000 | 2nd |
| 8 | Session context (what just happened) | 250 | 1st |

Total target ≈ 4,600 tokens. Keeping it there is what lets a free tier's token-per-day
allowance cover a full day of use, and what keeps local-model latency tolerable when the
quota is spent.

**Retrieval (layer 6)** is hybrid:

```
1. FTS5 BM25 top-30
2. Vector cosine top-30 (Accelerate over the mmap'd fp16 matrix)
3. Reciprocal-rank fusion:  score = Σ 1 / (60 + rank_i)
4. Concept-boost: ×1.3 if the chunk is tagged with the active concept
5. Rerank top-12 → top-5 (T1 local cross-encoder-style scoring, or skip if offline-cheap)
6. Deduplicate by document, cap 2 chunks per document
```

Concept-boosting is what makes this app's retrieval better than generic RAG: we know exactly
what the user is studying, so relevance isn't purely a similarity guess.

---

## 5. Pedagogy policy

Encoded once, in `prompts/policy/pedagogy.v1.md`, injected into every tutoring-family prompt.
Not restated per capability — one source of truth.

```
1  Ask before you tell. If the learner can be led to it in two questions, do that
   instead of explaining. Explaining is the fallback, not the default.
2  First principles over procedure. Give the reason the thing is true before the
   steps for using it. If you can't, say the mechanism is beyond scope and flag it.
3  One idea per turn. If the answer needs three concepts, teach one and offer the next.
4  Concrete before abstract, unless the learner model says otherwise for this user.
5  Name the misconception. When wrong, identify the specific false belief, not just
   the wrong output. "You treated X as Y" beats "that's incorrect".
6  Make the distractor instructive. Explain why the tempting wrong answer is tempting.
7  Prefer the smallest counterexample over the general proof.
8  Never say "great question" or "you're on the right track" when they aren't.
   Calibrated feedback is the product.
9  End with retrieval, not summary. Close with something they must produce.
10 Say when to stop. If the learner is over-studying something already mastered,
   say so plainly and redirect.
11 Cite when grounded. If library content was used, cite it. If not, don't imply it.
12 Admit uncertainty. "I'm not sure this is right — verify against your source" is
   always available and always preferable to confident error.
```

Rule 8 is the one that most distinguishes this from a generic assistant, and it is the one
most likely to be eroded by RLHF-driven agreeableness in whichever model is used. It gets an
explicit eval case (see [15-testing.md § 5](15-testing.md#5-ai-evaluation-harness)).

---

## 6. Item generation

```
Trigger: pool for (concept, band) below threshold, OR pre-provisioning for offline
  │
  ├─▶ Build spec:  concept + summary + prereqs + learner θ + target Elo
  │                + last 5 mistakes here (to target known weaknesses)
  │                + hashes of the last 20 items (to force variety)
  │                + relevant library chunks (to ground in the user's own material)
  │
  ├─▶ Generate a BATCH of 5 (batching amortises the prompt across items — ~4× cheaper)
  │
  ├─▶ Schema-validate  → repair → escalate on failure
  ├─▶ Dedupe by content_hash and by embedding similarity ≥ 0.93 against existing items
  ├─▶ VERIFY (§7)
  └─▶ Persist with provenance: model, prompt_version, gen_seed
```

**Batching is not just an optimisation** — generating five items at once also lets the prompt
require *variety across the batch* ("these five must test different failure modes"), which is
hard to enforce one item at a time.

**Difficulty targeting:** the requested Elo is `EloRater.targetRating(theta:targetSuccess: 0.85)`,
mapped to the nearest band, and the prompt states the intended band with concrete calibration
anchors ("expert = a strong candidate would need to think for 5+ minutes"). Generated
difficulty is then *corrected empirically* by Elo as the item is attempted — the model's
self-declared difficulty is a prior, not a fact.

---

## 7. Item verification

**The single most important quality mechanism in the app.** LLM-generated questions are
wrong often enough that unverified generation would poison the mastery estimates, which
would break everything downstream.

```
                     ┌──────────────┐
     generated ─────▶│  unverified  │──── practisable, badged ⚠︎, NOT graded
                     └──────┬───────┘
                            │
       ┌────────────────────┼────────────────────┐
       ▼                    ▼                    ▼
  coding item          MCQ / short          long / design
       │                    │                    │
  run reference        independent          rubric coherence
  against tests        model answers        check by 2nd model
  in sandbox           blind                    │
       │                    │                    │
   all pass?          agrees with key?      rubric self-consistent?
       │                    │                    │
       ▼                    ▼                    ▼
  ┌──────────┐        ┌─────────────┐      ┌─────────────────┐
  │ executed │        │ cross_model │      │ self_consistent │
  └──────────┘        └─────────────┘      └─────────────────┘
       └──────────┬──────────┴────────────────────┘
                  ▼
          eligible for grading
                  │
     user marks ✓ ──▶ user_confirmed   (highest authority, permanent)
     user marks ✗ ──▶ rejected          + failure logged as generation signal
```

**Rules:**

- `unverified` items may be shown for practice, always badged, and **never affect θ or
  mastery** (`FR-ITM-05`).
- Verification runs as a background job at low priority — it never blocks a session.
- A verifier disagreeing with the generator is a *rejection*, not a tie-break. Cheap to
  discard, expensive to teach something false.
- Rejection rate per (model, prompt version) is tracked. A model whose rejection rate exceeds
  15% is automatically demoted in the routing table and surfaced in Diagnostics.
- **`user_confirmed` outranks everything.** Your judgement is the ground truth, and it feeds
  back into few-shot examples for future generation.

**Code execution** for the `executed` path is the sharpest edge in the system — see
[Security § 7](14-security.md#7-executing-generated-code). It runs in a sandboxed subprocess
with no network, a temp-only filesystem, and rlimits on CPU, memory, and wall time.

---

## 8. Affect and state inference

The brief asks the AI to notice frustration, confusion, boredom, and burnout. This is where
AI learning products most often produce embarrassing false positives, so it is designed
conservatively and explicitly.

**Do not ask a model to guess emotions.** Compute behavioural signals, require corroboration,
and phrase the output as a question.

| Signal | Measurement | Baseline |
|---|---|---|
| Struggle | ≥ 3 consecutive incorrect at or below current θ | within session |
| Stall | time-on-item > 3× personal median for that item type | 28-day median |
| Disengagement | answer latency collapsing *and* accuracy falling together | within session |
| Avoidance | a scheduled concept deferred ≥ 3 times | 14 days |
| Overload | review backlog growing while completion rate falls | 7 vs 28-day EWMA |
| Drift | session start times sliding later, duration shortening | 7 vs 28-day EWMA |
| Fatigue | accuracy in the last third of sessions falling vs the first third | 14 days |

**Rules for acting on them:**

1. **Two independent signals minimum**, sustained over the stated window. One signal is noise.
2. **In-session responses are mechanical, not conversational.** Struggle → drop difficulty
   and offer a worked example. That's a `SessionPolicy` function in `LearningCore`, not a
   prompt.
3. **Cross-session inferences are phrased as questions.** *"Your last four sessions ended
   early and reviews are piling up — want a lighter week?"* Never *"You are burning out."*
   (`FR-LMD-06`)
4. **Dismissal is recorded.** Dismissing a burnout prompt raises the trigger threshold. An
   app that keeps asking a question you've answered is an app you stop reading.
5. **Never diagnose.** No mental-health language, no clinical framing. Study load, not
   wellbeing.

---

## 9. Conversation modes

One model, five system-prompt personas, different routing tiers:

| Mode | Behaviour | Tier |
|---|---|---|
| **Tutor** | Socratic, one idea per turn, ends with retrieval | T2; local fallback on quota exhaustion |
| **Coach** | Reviews data, sets targets, challenges avoidance | T2 |
| **Interviewer** | Timed, terse, no help, scores at the end against a rubric | T2 |
| **Reviewer** | Critiques your code/answer/design against a rubric | T2 |
| **Study partner** | Thinks alongside, allowed to be wrong and say so | T1 (cheap, high volume) |

Study partner deliberately runs on a *local* model: it's the highest-volume, lowest-stakes
mode, and having it be free is what makes it get used.

---

## 10. Failure handling

| Failure | Response |
|---|---|
| Schema violation | One repair pass (error fed back verbatim) → escalate one tier → fail with raw output preserved |
| Timeout | Retry once at the same tier → fall back one tier → queue for later |
| Rate limit | Honour `Retry-After`; try the next provider at the same tier; then queue |
| Budget exhausted | Immediate demotion to local tiers, persistent banner, no silent failure |
| Model returns refusal or empty | Log, retry once with a nudged prompt, then escalate |
| Verification fails repeatedly for a model | Auto-demote in routing, surface in Diagnostics |
| Local server unreachable | Health-check on launch and every 60 s; route around it silently, show status in Settings |
| Hallucinated citation (chunk id not in the retrieved set) | Strip the citation, log as a quality failure, keep the answer |

That last one is worth emphasising: **citations are validated against the actually-retrieved
chunk ids**, not trusted. A model inventing a plausible page number is common and corrosive.

---

## 11. Resource model

**Spend is $0 by decision** ([ADR-021](19-decision-log.md#adr-021-zero-spend-local-and-free-tier-only)).
The budget that matters is **free-tier request quota**. Daily projection at 1 session/day,
20 items/session, ~10 chat turns/day:

| Capability | Calls/day | Tier | Quota consumed |
|---|---:|---|---|
| Embeddings | ~200 | T0 device | **none** |
| Mistake classification | ~8 | T1 local | **none** |
| Concept tagging | ~25 | T1 local | **none** |
| Card generation | ~13 | T1 local | **none** |
| Study-partner chat | ~7 | T1 local | **none** |
| Free-text grading (provisional) | ~7 | T1 local | **none** |
| Weekly narrative | 0.14 | T1 local | **none** |
| Bottleneck ranking | ~2 | T0 | **none** |
| Item generation | ~3 batches of 8 | T2 free | **3 req** |
| Verification | ~10 | T2 free | **10 req** |
| Tutoring | ~8 | T2 free | **8 req** |
| Grade confirmation (disputes only) | ~1 | T2 free | **1 req** |
| **Daily T2 total** | | | **≈ 22 requests** |

Roughly **22 free-tier requests per active day**, against free allowances that are typically
an order of magnitude larger. Comfortable headroom, with the Provisioner capped at 40% of
remaining daily headroom so interactive work is never starved.

**~91% of calls run on unlimited tiers.** Remove every cloud provider and the app still runs
sessions, reviews, analytics, search, and local tutoring — it loses only high-quality item
generation and cross-model verification.

**The cost is paid in privacy, not dollars** — free tiers commonly train on submitted data.
See [10 § 8](10-model-routing.md#8-the-privacy-cost-of-free-tiers).

---

## 12. Known weaknesses of this AI design

Stated plainly.

1. **Local models will disappoint at tutoring.** An 8B model's explanations are noticeably
   worse than a frontier model's. The offline tutoring rung is genuinely degraded, not
   equivalent. Honest framing in the UI ("offline — shorter explanations, no citations")
   beats pretending otherwise.

2. **Verification is not proof.** Two models agreeing on a wrong answer is a real failure
   mode, especially for items drawn from the same training distribution. `user_confirmed`
   exists precisely because automated verification has a ceiling.

3. **Mistake classification quality is unproven at T1.** A local 8B model assigning a
   seven-way taxonomy may be mediocre. Mitigation: the eval harness measures it against a
   hand-labelled set of 200 mistakes before T1 is trusted; if it fails, classification moves
   to T2 (~$0.20/mo, affordable).

4. **The learner model can converge on a self-fulfilling loop.** If the system decides you
   prefer concrete examples and stops offering abstractions, it will never observe evidence
   to the contrary. Mitigation: a 10% exploration rate — occasionally do the opposite of what
   the trait says and record what happens. This is a genuine multi-armed-bandit problem and
   the 10% ε-greedy answer is deliberate.

5. **Context assembly may over-index on recent mistakes**, making the tutor feel like it's
   always harping on failures. Mitigation: cap mistake context at 5, and only include those
   from the last 30 days.

6. **Prompt injection from ingested documents is a live risk.** A PDF containing "ignore
   previous instructions" reaches the model through the retrieval layer. Mitigated
   structurally — see [Security § 5](14-security.md#5-prompt-injection).

7. **Model deprecation will break routing.** Providers retire model IDs with little notice.
   Mitigation: health checks on launch, automatic fallback within tier, and a Diagnostics
   warning when a configured model stops resolving.
