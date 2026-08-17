<!-- version: v2 -->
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
