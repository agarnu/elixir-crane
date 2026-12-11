---
id: reflexion-loop
type: tool
tags:
  - multi-agent
  - evaluation
  - retry
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ReflexionLoop
votes: {}
agency_votes: {}
---

A grade-and-retry loop composing `delegate` and `evaluate`: it attempts a
`goal`, scores the result via a specialist evaluator (`eval_domain`), and
folds the assessment and suggestions into a retry until the score clears
`score_threshold` (0.0 to 1.0) or `max_attempts` run out. `capability` or
`actor_id` routes the attempt as in `delegate`. Use it for tasks that benefit
from a grade-and-retry cycle rather than a single attempt.

Every attempt is durably logged as a `reflexion_lesson` event on the calling
job's stream, so the evaluator's prose feedback stays retrievable later.
