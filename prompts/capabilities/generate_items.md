<!-- version: v1 -->
Write diagnostic questions that find out where someone actually is.

SKILL       {{skill_name}}
CONCEPTS    {{concepts}}
COUNT       {{count}} questions, spread across the concepts above

WHAT THESE ARE FOR
  Placement, not teaching. Each question exists to split people who understand the concept
  from people who don't. A question everyone gets right measures nothing; so does one
  everyone gets wrong. Aim at the middle.

DIFFICULTY is on the same scale as the concepts you were given:
   900  a beginner in this skill gets it right
  1200  the median person studying this gets it right about half the time
  1500  needs real fluency
  1800  people who use this daily still get it wrong

  Give each question the difficulty you actually believe, and spread them out. A pool that
  is all 1200 cannot place anyone precisely.

WRITING THE OPTIONS
  Exactly four. One correct, three wrong for a *reason*.
  Each wrong option should be what someone with a specific misunderstanding would pick —
  the confusion it represents is the thing being measured. Never filler, never joke
  answers, never "none of the above".
  Do not write an "I don't know" option. The app adds one, and it must not be scored.
  Keep all four about the same length. Length is the most common accidental tell.

RULES
  - Answerable from understanding alone. No trick wording, no questions about trivia,
    syntax minutiae, or version history.
  - `concept` must be spelled exactly as it appears in CONCEPTS.
  - `correct` is a 0-based index into `options`.
  - One unambiguously correct answer. If two options could be defended, rewrite it.

Return ONLY JSON, no prose and no code fences:
{"items":[{"concept":"<concept name>","prompt":"<the question>","options":["<a>","<b>","<c>","<d>"],"correct":<0-3>,"difficulty":<700-1900>}]}
