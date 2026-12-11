---
id: spawn-actor
type: tool
tags:
  - governance
  - bootstrap
  - self-improvement
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.SpawnActor
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Spawn a brand-new specialist actor: writes a fresh soul.md and registers it
with the expertise directory. It is the path from "the system needs a
capability nobody covers" to a new actor existing. Use `find_capability`
first, and spawn only when no existing actor (or a fork of one via
`patch_skill`) genuinely covers the need.

Provide `actor_id` (kebab-case), `capabilities` (comma-separated), `role` (one
line, 12 to 200 characters: what the actor does), `description` (the soul
body: purpose, when to activate, how to work) and `rationale` (why the system
needs this actor; audited). Optionally `tags`, `neighborhood` (existing tools
or actors it works with), or `soul` (the whole soul.md text, in place of the
fields above).

Safety posture (hardwired, not caller-controllable):

- A new actor is born with no agency: `agency_level: 0`. Elevation goes
  through the standard agency_votes endorsement mechanism.
- It starts `status: shadow`, discoverable but not live-routable until it is
  admitted through a reviewed decision. A spawn never serves the job that
  needed it.
- It is always `type: specialist`; `module:` and `handler:` bindings are
  rejected, because a spawned soul must never name executable code.
- Every spawn is recorded on the governance event stream and in the soul's own
  Provenance section.

The governing lane that admits spawned actors is off by default in this
version, so a spawned actor normally stays unrouted and the call may be
refused. Spawn never overwrites: an existing actor id is an error, not an
update.
