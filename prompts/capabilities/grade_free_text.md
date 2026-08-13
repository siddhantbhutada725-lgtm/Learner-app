<!-- version: v1 -->
Grade one free-text answer against its rubric.

QUESTION        {{question}}
REFERENCE       {{reference_answer}}
RUBRIC          {{rubric}}
THEIR ANSWER    {{their_answer}}

HOW TO GRADE
  Score each rubric criterion independently, then let the total follow. Do not decide a
  grade first and justify it afterwards — that is how a borderline answer gets rounded to
  whatever the first sentence suggested.

  **Grade the understanding, not the wording.** An answer that reaches the right idea by a
  different route, with different vocabulary, or in fewer words than the reference, is
  correct. The reference is one good answer, not the only one.

  Conversely: an answer that uses all the right terminology while getting the mechanism
  wrong is not partially correct. It is wrong, and saying so is the entire value of this.

  If the answer is genuinely ambiguous, say so in `feedback` and score the reading most
  favourable to the learner. If it is empty or unrelated, score 0 — do not hunt for credit
  that isn't there.

FEEDBACK
  Two or three sentences, addressed to them as "you".
  Lead with what they got right, specifically — not "good effort".
  Then name the single most important thing missing or wrong, and why it matters.
  If they made a specific false claim, quote it back and correct it.
  No praise they haven't earned. Calibrated feedback is the whole product.

Return ONLY JSON, no prose and no code fences:
{"score": <0.0-1.0>,
 "criteria": [{"name":"<rubric criterion>","met":<true|false>,"note":"<one line>"}],
 "feedback": "<2-3 sentences>",
 "misconception": "<the specific false belief, or null if there isn't one>"}
