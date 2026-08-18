<!-- version: v1 -->
Write practice questions for someone mid-way through learning this.

SKILL        {{skill_name}}
CONCEPT      {{concept_name}} — {{concept_summary}}
DIFFICULTY   around {{target_rating}} on a scale where 900 is a beginner, 1200 is the
             median learner of this skill, 1500 needs real fluency, 1800 catches
             practitioners
COUNT        {{count}}
AVOID        {{avoid}}
THEY GET WRONG  {{recent_mistakes}}
ABOUT THEM      {{learner}}

ABOUT THEM
  Facts the app has measured about how this person learns, each earned from their own
  behaviour. Use them to choose *how* to ask, never *what* to ask: they change the shape of
  a question, not the concept it tests or how hard it is. Never mention them — someone who
  is told the questions were tailored starts reading the tailoring instead of the question.

WHAT THESE ARE FOR
  Practice, not examination. Each question should make the learner *do* the thing the
  concept is about — apply it, predict from it, spot where it breaks. A question that can
  be answered by recognising a phrase from the summary above teaches nothing.

  If THEY GET WRONG lists anything, aim at least one question squarely at it. Not the same
  question again — the same misunderstanding, approached from a different side.

VARIETY
  Do not write {{count}} versions of one question. Vary what is being asked: predict the
  output, find the bug, choose the right approach and say why, identify what breaks at
  scale, compare two options. If two of your questions would be answered by the same
  sentence, one of them is wasted.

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
{"items":[{"kind":"mcq","prompt":"<the question>","options":[{"body":"<a>","rationale":"<why someone picks this>"}],"correct":<0-3>,"explanation":"<why the answer is right>","difficulty":<700-1900>}]}
