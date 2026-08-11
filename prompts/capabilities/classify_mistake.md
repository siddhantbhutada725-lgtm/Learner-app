<!-- version: v1 -->
Classify one learning mistake. Be precise and be brief.

QUESTION      {{question}}
CORRECT       {{correct_answer}}
THEIR ANSWER  {{their_answer}}
CONCEPT       {{concept}}
TIME TAKEN    {{latency_seconds}}s (their median for this type: {{median_seconds}}s)
CONFIDENCE    {{confidence}}/5

CATEGORIES (choose exactly one)
  conceptual       holds a false belief about how something works
  procedural       understands it, executed the steps wrongly
  careless         knew it, slipped — usually fast and confident
  recall           couldn't retrieve something previously known
  time_management  ran out of time or rushed
  misread          answered a different question than the one asked
  overconfidence   high confidence, wrong, on something not yet established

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
