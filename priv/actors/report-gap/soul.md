---
id: report-gap
type: tool
tags:
  - improvement
  - self-improvement
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ReportGap
votes: {}
agency_votes: {}
---

Report a guidance-reality mismatch you noticed during a task: an actor's
soul.md guidance does not match observed behavior. For example, the soul says
to use a parameter that produces bad results, or references a function that no
longer exists.

Give `actor_id` (the actor whose guidance is wrong) and `evidence` (what you
observed that contradicts the guidance). Optionally give `section` (the soul
section that is wrong), `proposed_fix`, and `gap_type`:
`guidance_mismatch` (default), `missing_coverage` or `stale_reference`.
