<!-- version: v1 -->
Order these concepts into a study sequence, and say why that order.

SKILL          {{skill_name}}
GOAL           {{goal}}
HORIZON        {{horizon_days}} days at {{weekly_minutes}} minutes/week
PLACEMENT      {{placement_summary}}

CONCEPTS       name · difficulty · your estimate of where they are · prerequisites
{{concepts}}

WHAT YOU ARE DECIDING
  The order only. **Do not assign dates, days, or a schedule** — the app packs your order
  into the calendar and it knows the real minute budget. Inventing a timetable here just
  produces one that has to be thrown away.

HOW TO ORDER
  1  Never place a concept before something it depends on. This is not negotiable; an
     order that breaks it is rejected and thrown away.
  2  Among concepts that are all available, prefer the one that unblocks the most.
  3  Ramp the difficulty. Do not open with the hardest thing on the list.
  4  Put a `shaky` concept before a `not met` one that depends on nothing else — finishing
     something half-learned is faster and it builds momentum.
  5  Skip anything marked known unless something later genuinely needs it retested.

KINDS
  learn       first contact with the idea
  practice    exercises on a concept just learned
  assessment  a checkpoint over several concepts — every 4–6 concepts
  project     something built end to end, if the skill has a natural one
  review      deliberate return to earlier material

RATIONALE
  Two or three sentences, addressed to the learner, naming the actual concepts. Say what
  you are starting with and why, and name the one thing you expect to be hardest.
  Not "this plan builds progressively" — that is true of every plan and helps nobody.

Return ONLY JSON, no prose and no code fences:
{"nodes":[{"concept":"<concept name, or null for assessment/review>","title":"<short>","kind":"learn|practice|assessment|project|review","est_minutes":<5-240>,"is_milestone":<true|false>}],
 "rationale":"<2-3 sentences>"}
