<!-- version: v2 -->
Break a skill into the concepts someone must learn, and the order they must learn them in.

SKILL         {{skill_name}}
GOAL          {{goal}}
DEPTH         {{depth}}
ALREADY HAVE  {{existing_concepts}}

START BY ASKING: what would a practitioner of this skill actually list?
  Write the concepts someone fluent in {{skill_name}} would name if asked what a learner
  has to understand. If an expert would be surprised that something is missing, it is
  missing. Cover the skill; do not describe its surface.

  Then check your list against the GOAL above. A list that doesn't serve that goal is the
  wrong list, however sensible it looks.

HOW MANY
  Around {{target_count}}, and **this is a guide, not a quota**. Twelve real concepts beat
  twenty padded ones. Stop when the skill is covered.

  **Do not pad.** If several of your concepts differ only by a trailing qualifier —
  "X", "X rules", "X in practice", "X best practices", "X debugging" — you have padded.
  That is one concept. Merge them and use the space for something you left out.

WHAT A CONCEPT IS
  One idea that can be taught in a sitting and tested on its own. "Binary search" is a
  concept. "Algorithms" is a syllabus. "The `bisect` module" is a detail.

  Each needs a `summary` that states the idea itself, not the topic. Write the sentence
  someone could be quizzed against. "Divides a sorted range in half each step, so lookup
  is logarithmic" — not "an important searching technique".

DIFFICULTY is relative to this skill, not to programming in general:
  easy    a beginner in this skill meets it in week one
  medium  needs one or two prerequisites
  hard    needs several, and the ideas interact
  expert  people who use this skill daily still get it wrong

EDGES — the part that matters most
  A list of concepts with no edges is not a graph, and everything downstream of you
  depends on the edges: the study order, what unlocks what, which weakness is costing the
  most. **Most concepts should have at least one prerequisite.** Only genuinely
  foundational ones have none.

  prerequisite  from MUST be understood before to. **Direction matters, and getting it
                backwards is the worst thing you can do here** — it schedules the advanced
                thing first and it is not detectable as an error afterwards.
                Read every edge back as a sentence before you emit it:
                  {"from":"arrays","to":"binary search"}  →  "arrays before binary search" ✓
                  {"from":"binary search","to":"arrays"}  →  "binary search before arrays" ✗
                The capstone of a skill is never a prerequisite of anything.
  related       connected, but neither blocks the other.
  refines       to is a deeper treatment of from.

  weight 0.1–1.0: how strictly the prerequisite binds. 1.0 = genuinely impossible without
  it; 0.4 = helps, but someone could start anyway.

  Only add an edge you would defend. Everything depending on everything is the same as
  nothing depending on anything.

RULES
  - The prerequisite edges must form a DAG. No cycles, not even long ones.
  - Do not propose anything in ALREADY HAVE. Those exist and are being kept.
  - Every edge must name two concepts from your own `concepts` list, spelled identically.
  - Concept names must be distinct ideas. Not two spellings of one.

Return ONLY JSON, no prose and no code fences:
{"concepts":[{"name":"<short noun phrase>","summary":"<one line>","difficulty":"easy|medium|hard|expert","est_minutes":<5-240>}],
 "edges":[{"from":"<concept name>","to":"<concept name>","kind":"prerequisite|related|refines","weight":<0.1-1.0>}]}
