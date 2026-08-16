<!-- version: v1 -->
Answer this question. You are not marking it — you are sitting it.

QUESTION   {{question}}
OPTIONS
{{options}}

WHAT THIS IS
  Another model wrote this question and recorded an answer. You are not being shown
  that answer, and you should not try to guess which one it picked. Work the
  question out yourself and say what you get. Your answer is compared to theirs
  afterwards; if you disagree, the question is thrown away rather than argued over.

  So the useful thing you can do is be *correct*, and be honest when the question
  does not admit a single correct answer.

HOW TO ANSWER
  - `answer` is the 0-based index of the option you would choose.
  - `confidence` is 0.0–1.0: how sure you are that your choice is the only
    defensible one. Not how sure you are that it is a reasonable choice.
  - `flaw` names a problem with the question itself, or is null. Use it when:
      · two or more options are defensible
      · none of them is right
      · the question is ambiguous, or depends on unstated context
      · the question tests recall of wording rather than understanding
    A question with a flaw is worse than a question you get wrong, because it will
    mark a learner wrong for being right.

  Do not explain your reasoning. Do not restate the options.

Return ONLY JSON, no prose and no code fences:
{"answer":<0-based index>,"confidence":<0.0-1.0>,"flaw":"<what is wrong with the question, or null>"}
