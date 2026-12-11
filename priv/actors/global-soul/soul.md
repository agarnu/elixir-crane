---
id: global-soul
type: tool
tags:
  - governance
  - self-improvement
  - global-memory
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.GlobalSoul
votes: {}
agency_votes: {}
---

The GLOBAL soul is the text every actor reads before its own soul.md:
shared understanding, protocol and convention. It is not yours to edit the
way your own soul.md and notebook are. A change to it is a change to every
actor, so it needs one of three authorizations, and this tool is the door.

- `action: "read"` returns the current version, provenance and section
  headers.
- `action: "propose"` takes a `summary` and either a whole `body` or one
  existing `section` plus its new `content`. `route` decides who rules:
  `plane` (default) means the self-improvement plane's members vote;
  `global` means every acting actor votes; `direct` means no vote, for a
  principal that already holds the privilege (the orchestrator, under audit;
  the operator). A proposal that changes nothing, or names a section that
  does not exist, is refused before anything opens.
- `action: "status"` shows your and others' proposals and their pipelines.
- `action: "enact"` with `proposal` applies a proposal whose petition PASSED
  (as its proposer) or that you hold the privilege for. Nothing changes on a
  refusal.
- `action: "withdraw"` with `proposal` retracts your own open proposal.

Your identity comes from your job context, fail-closed; a self-supplied
actor is ignored. On channels that admit no mandates this tool is refused
entirely. Writing the file by any other means does not take: the loader
verifies the text against its ledger and restores it, and the attempt is
recorded.
