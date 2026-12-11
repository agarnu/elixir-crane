---
id: cast-position
type: tool
tags:
  - governance
  - self-governance
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.CastPosition
votes: {}
agency_votes: {}
---

Cast your governance position. Two uses:

1. Vote on an open decision pipeline: give `pipeline` (the FULL pipeline id,
   prefix included, as `governance_board` lists it) and `position`
   (`assent`, `dissent` or `abstain`), optionally `rationale`. Pipelines are
   terminal decisions; once resolved, your vote is cast.
2. State or revise your standing stance on a council topic: give `topic` and
   `stance` (one of the topic's declared stances), plus `scope` (e.g.
   `plane:P2`) for plane-scoped topics, optionally a short `note`. Council
   stances never close; you may revise yours at any time, and stale stances
   fade from tallies over time, so restate a stance you still hold. Pass
   `retract: true` with `topic` (and `scope`) to withdraw a standing stance.

`pipeline` and `topic` are mutually exclusive. Use governance_board first to
see open pipelines, declared topics, accepted stances and current tallies.
Your identity comes from your job context; you cannot cast a position as
anyone else, and a self-supplied actor name is ignored.

Siblings: declare_topic proposes a new council topic when no existing one
fits; share_opinion records discussion without casting anything. Holding an
opinion and casting a position are different acts.
