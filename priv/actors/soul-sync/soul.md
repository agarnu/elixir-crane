---
id: soul-sync
type: tool
tags:
  - meta
  - self-update
  - versioning
neighborhood:
  - skill-forge
  - patch-skill
agency_level: 0
status: active
module: Crane.Tools.SoulSync
votes: {}
agency_votes: {}
---

An actor's door to its own staged soul.md update. When a newer version of a
soul has been staged upstream (from the install's shipped files at boot, or
pushed by the operator without a rebuild), `diff` shows what it changes and
`adopt` brings it live, for the actor itself, an actor it tutors, or
(orchestrator) a non-agentic actor (`actor_id`, default yourself). `pending`
lists every staged candidate. Adoption keeps bonds, tutor, agency, status and
store ownership as they are live, archives the old stable, and records who
decided and by which route. Candidates nobody acts on are adopted by the
periodic sync pass after their grace period.

It cannot edit text (use patch_skill) and cannot change code.
