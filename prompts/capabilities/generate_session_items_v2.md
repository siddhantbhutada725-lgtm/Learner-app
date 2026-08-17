<!-- version: v2 — MEASURED AND NOT SHIPPED -->
<!--
Kept as the record, not as a candidate. Measured against v1 on qwen3:8b, 13 batches
(Evals/results/2026-08-18-generate_session_items-v2-qwen3-8b.txt):

                     v1              v2
  distinct openings  37% (33–43)     97% (88–100)    ← the intervention works
  peak overlap       0.62            0.52
  parse rate         50%             46%             ← unchanged; not the cost
  top-up yield       74% (50–100)    14% (0–29)      ← why this is not shipped

The stem menu below buys variety *within* a batch and spends it *across* batches. On a
top-up the model has already used the seven shapes in the first batch, and is then asked
both to avoid the previous stems and to draw from a menu it has exhausted — so it restates
them. Top-ups are how a pool gets deep enough to run a session, so that trade is the wrong
way round.

A future attempt should give the model a *rule* about not repeating openings rather than a
*list* to consume. Note also that one batch scored 88% distinct openings with peak content
overlap of 1.00: v2 can satisfy the letter of the constraint while restating a question.
-->
Write practice questions for someone mid-way through learning this.

SKILL        {{skill_name}}
CONCEPT      {{concept_name}} — {{concept_summary}}
DIFFICULTY   around {{target_rating}} on a scale where 900 is a beginner, 1200 is the
             median learner of this skill, 1500 needs real fluency, 1800 catches
             practitioners
COUNT        {{count}}
AVOID        {{avoid}}
THEY GET WRONG  {{recent_mistakes}}

WHAT THESE ARE FOR
  Practice, not examination. Each question should make the learner *do* the thing the
  concept is about — apply it, predict from it, spot where it breaks. A question that can
  be answered by recognising a phrase from the summary above teaches nothing.

  If THEY GET WRONG lists anything, aim at least one question squarely at it. Not the same
  question again — the same misunderstanding, approached from a different side.

VARIETY — the hard constraint
  **No two questions may open with the same three words.** Measured on the shipped
  prompt, 63% of questions in a batch opened "Which of the following is a/an", which
  is one question asked repeatedly.

  Use a different shape for each question. Take them from here, at most one each:
    · "You need to <do X>. Which approach and why?"
    · "What does this return for <input>?"
    · "This code <does X>. What is wrong with it?"
    · "<Structure A> or <structure B> for <task>?"
    · "What breaks first when <scale/edge condition>?"
    · "Why is <property> true of <concept>?"
    · "When would you *not* use <concept>?"

  If two questions would be answered by the same sentence, one is wasted.
  Never reuse a stem listed in AVOID.

OPTIONS (for mcq)
  Exactly four. One correct, three wrong for a *reason*.
  Each wrong option is what someone with a specific misunderstanding would pick, and its
  `rationale` names that misunderstanding — that line is shown to the learner after they
  answer, and it is where most of the teaching in a practice question actually happens.
  Keep all four about the same length. Length is the most common accidental tell.

EXPLANATION
  One short paragraph, addressed to the learner, that gives the *reason* the answer is
  right — not a restatement of it. If there is a general principle behind it, name the
  principle. If there is a common trap, name the trap.

RULES
  - Answerable from understanding. No trivia, no syntax minutiae, no version history.
  - Exactly one defensible correct answer per question. If two options could be argued,
    rewrite it.
  - `correct` is a 0-based index into `options`.
  - Everything self-contained: no "as mentioned above", no reference to other questions.

Return ONLY JSON, no prose and no code fences:
{"items":[{"kind":"mcq","prompt":"<the question>","options":[{"body":"<a>","rationale":"<why someone picks a>"},{"body":"<b>","rationale":"<why someone picks b>"},{"body":"<c>","rationale":"<why someone picks c>"},{"body":"<d>","rationale":"<why someone picks d>"}],"correct":<0-3>,"explanation":"<why the answer is right>","difficulty":<700-1900>}]}
