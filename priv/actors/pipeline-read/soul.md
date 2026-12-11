---
id: pipeline-read
type: tool
tags:
  - governance
  - self-governance
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.PipelineRead
votes: {}
agency_votes: {}
---

Read ONE governance pipeline whole before you vote on it (read-only). Params:
`pipeline`, the pipeline id (`pipe-graph_patch-...`, `pipe-actor_spawn-...`);
optionally `job` (one of the context ids the result lists) to read that job's
record instead, with `from` (a step number) to continue a long record.

It returns:

- `pipeline`: kind, status, proposer, threshold, roster, the positions cast
  so far with their defenses, and every subject field untruncated
- `soul`: when the pipeline is about an actor, its status, capabilities,
  neighborhood and its whole soul text as the directory holds it
- `trial`: when the pipeline names a trial job, that job's record, meaning
  what it was asked, every call and result, and its ending

Use it when you are asked to vote on something whose summary is not the whole
of it, above all an ADMISSION vote, whose subject is a record: the actor's
soul, the gap-triage verdict that asked for it, and the trial job that tested
it. Judge the record, not the summary.
