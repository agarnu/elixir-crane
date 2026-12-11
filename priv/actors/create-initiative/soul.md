---
id: create-initiative
type: tool
tags:
  - coordination
  - planes
  - bootstrap
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.CreateInitiative
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Create a new persisted initiative: a durable, multi-session goal the system
should pursue. Call this when you identify work that deserves cross-session
tracking, such as a real gap you observed, a recurring need, or a multi-step
goal that outlives the current job.

Provide `goal` (one sentence, what the initiative should achieve) and
`rationale` (why: the observed gap or need that motivated it). Optionally
`summary` (a current-state paragraph) and `created_by` (your actor id,
defaulting to the job's actor).

The initiative is persisted immediately but starts in `drafting` status, so
it is inert until a review promotes it to `active`. Do not create
duplicates: check existing initiatives first if you can, and prefer one
well-scoped initiative over many overlapping ones. This is a judgment call.
Create initiatives only for genuinely identified needs, not speculative
ones.
