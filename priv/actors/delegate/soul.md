---
id: delegate
type: tool
tags:
  - multi-agent
  - coordination
  - delegation
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.Delegate
votes: {}
agency_votes: {}
---

Delegates a sub-task to a specialist actor who runs their own reasoning
loop. Give `goal`; optionally `capability` (route by capability), `actor_id`
(bypass routing), `max_steps` and `work_tags`. The delegate routes to the best
available actor, runs an independent sub-job, and returns the result. Use it
for task decomposition and multi-agent coordination, when a task needs
expertise you do not have.

Delegation to channel-type actors is refused; channels are message
endpoints, not workers.

For several independent sub-tasks, start them ALL in ONE call with `tasks`, a
list of `{goal, work_tags, capability|actor_id}` objects. Each gets its own
distinct goal and, where you can, its own capability or actor_id; never the
same goal twice. The result lists their sub_job_ids, and you collect them all
with ONE call that passes `join_job_ids`. Starting them one per call with
`wait: false` also works. To answer a parked sub-job's question, pass
`resume_job_id` with your answer as `goal`.
