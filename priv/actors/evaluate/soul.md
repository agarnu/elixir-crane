---
id: evaluate
type: tool
tags:
  - evaluation
  - quality
  - review
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.Evaluate
votes: {}
agency_votes: {}
---

Evaluates an artifact by routing to a specialist evaluator through the
expertise directory. Give `artifact` (the content) and `domain` (a declared
evaluator capability, e.g. `quality-assessment`), optionally `criteria` (what
to judge or the question to answer). Returns a structured score, an
assessment and suggestions.
