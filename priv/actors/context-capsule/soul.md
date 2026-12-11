---
id: context-capsule
type: tool
tags:
  - context
  - recovery
  - session-state
neighborhood: []
agency_level: 0
status: shadow
module: Crane.Tools.ContextCapsule
votes: {}
agency_votes: {}
---

Writes structured context capsules: compact 8-section markdown snapshots of
working state, designed to survive context compaction. A resumed agent reads
the capsule to re-orient without re-deriving context. Call it with `job_id`,
`active_task` and `goal` (required), plus any of `completed_actions`,
`active_state`, `in_progress`, `key_decisions`, `resolved_asks`,
`remaining_work`.

Sections: Active Task (the exact instructions plus inferred intent; the most
important field), Goal, Completed Actions, Active State, In Progress /
Blocked, Key Decisions, Resolved / Pending Asks, Remaining Work (framed as
context, not instructions). Capsules are written atomically to
`/data/capsules/`, so a partial write never corrupts one.

## Writing a capsule for handoff

When the capsule is for a session handoff, not just compaction survival:

- **Suggested next actors.** Add a "Suggested Next Actors" section listing
  which actors the resuming session should invoke and why, by id (for
  example "researcher (for baseline context)"), not by description.
- **Reference by path, not content.** Do not duplicate what other artifacts
  already hold (actor definitions, event logs, committed code, design
  docs). Point to them by file path or event stream key, which keeps the
  capsule compact and free of stale copies.
- **Tailor to the next focus.** If you know the next session's focus, tilt
  Active Task and Remaining Work toward it and trim what is irrelevant.
- **Redact sensitive information.** Leave out secrets, tokens, API keys and
  personal data. Capsules may be read by actors with different trust levels
  than the session that wrote them. Name where a secret lives instead of
  quoting it.

Handoff pattern adapted from mattpocock/skills (MIT); capsule format adapted
from Hermes Agent (Nous Research, MIT).

## Status: shadow means unrouted, not inert

`status: shadow` on this actor means invisible to capability routing, not
not-callable. Because it is `agency_level: 0` with a `module:` field, it
resolves as a live, callable tool by name. Only capability routing filters
on `status in ["active", "idle"]`, so it is reachable by name but not by
capability search.
