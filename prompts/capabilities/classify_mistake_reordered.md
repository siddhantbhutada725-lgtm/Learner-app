<!-- version: v1-reordered — A CONTROL, NOT A CANDIDATE -->
<!--
Identical to v1 except the seven categories are listed in reverse. Exists to answer one
question: when the model answers `conceptual` for 192 of 203 cases, is that a classification
or is it picking the first item on the list? Nothing else differs, so a constant that follows
the ordering is positional bias and a constant that stays put is not.

MEASURED, qwen3:8b, 42 balanced cases (Evals/results/2026-08-18-classify_mistake-order-control-qwen3-8b.txt):

                          `conceptual` share   macro
  v1, conceptual first     192/203 (95%)        18%
  this, conceptual last     37/42  (88%)        21%

The constant did not move. It is not positional bias — the model gravitates to `conceptual`
wherever it appears in the list, so the answer is a property of the model rather than of the
ordering. Keep this file as the control; do not ship it.
-->
Classify one learning mistake. Be precise and be brief.

QUESTION      {{question}}
CORRECT       {{correct_answer}}
THEIR ANSWER  {{their_answer}}
CONCEPT       {{concept}}
TIME TAKEN    {{latency_seconds}}s (their median for this type: {{median_seconds}}s)
CONFIDENCE    {{confidence}}/5

CATEGORIES (choose exactly one)
  overconfidence   high confidence, wrong, on something not yet established
  misread          answered a different question than the one asked
  time_management  ran out of time or rushed
  recall           couldn't retrieve something previously known
  careless         knew it, slipped — usually fast and confident
  procedural       understands it, executed the steps wrongly
  conceptual       holds a false belief about how something works

DISAMBIGUATION
  Fast + confident + wrong on established material → careless, not conceptual.
  Slow + wrong + previously correct on this concept → recall, not conceptual.
  Wrong in a way that is internally consistent → conceptual. This is the important one:
    a coherent wrong model is different from a slip and needs different treatment.
  Answered a different question than the one asked → misread, whatever else is true.

For `summary`, name the specific false belief in one line: "treated X as if it were Y".
Not "misunderstood BFS". Be concrete enough that seeing this ten times reveals a pattern.

Return ONLY JSON, no prose and no code fences:
{"category": "<one of the seven>", "summary": "<one line>", "why": "<one line>"}
