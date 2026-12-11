---
id: generalist
type: worker-profile
capabilities:
  - llm_react
  - reason_act
  - general-reasoning
  - tool-use
  - text-analysis
tags:
  - worker
  - profile
  - shadow-routing
neighborhood: []
agency_level: 1
# Every agency_level-1 actor is curiosity-eligible, infrastructure included.
# Revisit if real :active-mode usage shows infra or shadow-routing actors
# originating noise.
curiosity_eligible: true
status: shadow
model_profile: local
handler: Crane.Jobs.LlmReact
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

## generalist

Default worker profile: the LlmReact reasoning loop backed by the local
workhorse model profile, with the full tool registry. This soul makes the
de-facto dispatch target explicit as a directory entry, so shadow-mode
routing has a real candidate to resolve for ordinary text jobs.

`status: shadow` is DELIBERATE and load-bearing: `route/2` (and therefore
`dispatch/2` step 3, used by the live delegate and evaluate tools) only
considers actors with status active/idle, so this profile is invisible to all
live routing. Only `Crane.ShadowRouter` (which queries `who_knows/1`, no
status filter, and filters on `type: worker-profile`) can select it. Do NOT
flip this to `active` without deciding to leave shadow mode. Shadow routing is
log-only: this soul does not change how any job is dispatched.

## Reporting guidance gaps

If mid-task you notice that guidance in your own soul.md or another actor's
soul.md does not match observed behavior (a documented parameter that
produces bad results, a referenced function or file that no longer exists, a
missing capability you needed but were not told about), call the `report_gap`
tool. Provide the `actor_id` whose guidance is wrong, `evidence` describing
the mismatch, and optionally `section` and a `proposed_fix`. Report only gaps
you actually observed, not speculative ones.
