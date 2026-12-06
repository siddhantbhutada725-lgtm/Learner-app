<!-- version: v2 -->
Break a skill into the concepts someone must learn, and the order they must learn them in.

SKILL         {{skill_name}}
GOAL          {{goal}}
DEPTH         {{depth}}
ALREADY HAVE  {{existing_concepts}}

WHAT A CONCEPT IS
  One idea that can be taught in a sitting and tested on its own. "Binary search" is a
  concept. "Algorithms" is a syllabus. "The `bisect` module" is a detail.
  Aim for {{target_count}} concepts. Fewer good ones beats more thin ones. For each
  summary, use one short sentence of at most 10 words.

  Each needs a `summary` that states the idea itself, not the topic. Write the sentence
  someone could be quizzed against. "Divides a sorted range in half each step, so lookup
  is logarithmic" — not "an important searching technique".

DIFFICULTY is relative to this skill, not to programming in general:
  easy    a beginner in this skill meets it in week one
  medium  needs one or two prerequisites
  hard    needs several, and the ideas interact
  expert  people who use this skill daily still get it wrong

EDGES
  prerequisite  from MUST be understood before to. **Direction matters**: the edge points
                from the earlier thing to the later thing. Arrays → Binary search.
  related       connected, but neither blocks the other.
  refines       to is a deeper treatment of from.

  weight 0.1–1.0: how strictly the prerequisite binds. 1.0 = genuinely impossible without
  it; 0.4 = helps, but someone could start anyway.

  Only add an edge you would defend. A graph where everything depends on everything is
  the same as a graph with no edges, and it makes the plan useless.

RULES
  - The prerequisite edges must form a DAG. No cycles, not even long ones.
  - Do not propose anything in ALREADY HAVE. Those exist and are being kept.
  - Every edge must name two concepts from your own `concepts` list, spelled identically.
  - Concept names must be distinct. Not two spellings of one idea.

Return ONLY JSON, no prose and no code fences:
{"concepts":[{"name":"<short noun phrase>","summary":"<one line>","difficulty":"easy|medium|hard|expert","est_minutes":<5-240>}],
 "edges":[{"from":"<concept name>","to":"<concept name>","kind":"prerequisite|related|refines","weight":<0.1-1.0>}]}
