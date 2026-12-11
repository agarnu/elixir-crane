---
id: code-review
type: tool
tags:
  - self-modification
  - review
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.CodeReview
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Record your independent verdict on someone else's filed code proposal
(`proposal_id`): `pass`, or `dissent` naming the line and the reason (at
least 20 characters). Rebuild the proposal from its recorded bytes with
code_build (`proposal_id`) first and cite that build as `build_id`. A dissent
holds the proposal. You cannot review your own proposal.
