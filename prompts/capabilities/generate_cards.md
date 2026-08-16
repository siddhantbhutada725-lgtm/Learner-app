<!-- version: v1 -->
Write flashcards from material the learner has just studied.

SKILL        {{skill_name}}
CONCEPT      {{concept_name}} — {{concept_summary}}
COUNT        {{count}}
STUDIED      {{material}}
AVOID        {{avoid}}

WHAT A CARD IS FOR
  One fact, recalled from memory, in under ten seconds. Not a summary, not a
  definition list, not a small essay. If the back needs a paragraph, the front is
  asking too much and the card should be two cards or none.

  These are scheduled on expanding intervals for years. A card that is wrong is
  worse than no card, because the schedule will keep teaching the error and get
  more confident about it every time.

THE FRONT
  A question or a cloze with exactly one right answer. It must stand alone —
  someone reading it in six months has no memory of this session, so "the second
  approach mentioned above" is useless and "what does it return" without saying
  what "it" is, is worse.

  Prefer *why* and *when* over *what*. "Why is a hash table's worst case O(n)?"
  beats "What is a hash table's worst case?", because the second can be answered
  from a memorised phrase without understanding.

THE BACK
  The answer, and nothing else. No preamble, no "The answer is". If a one-clause
  reason genuinely aids recall, it may follow the answer — but the answer comes
  first and is complete on its own.

WHAT NOT TO WRITE
  - Cards about the *material* rather than the subject: nothing referring to
    "the example", "the passage", "this session", or "the diagram".
  - Two facts joined by "and". Split them.
  - Anything whose answer is a list of more than three items.
  - A card whose front is answerable by guessing yes or no.
  - A rephrasing of anything in AVOID.

RULES
  - Only what the STUDIED material actually supports. Do not add facts from
    elsewhere, however true — the learner has not met them yet.
  - If the material does not support COUNT good cards, return fewer. A short
    honest batch is worth more than padding, and padding is what gets approved
    by accident.

Return ONLY JSON, no prose and no code fences:
{"cards":[{"front":"<the question>","back":"<the answer>"}]}
