---
id: workshop
type: tool
tags:
  - governance
  - propagation
  - workshop
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.Workshop
votes: {}
agency_votes: {}
---

Work on one open need (a trace) with a group when one actor is not enough. A
workshop is a small group convened around one trace; it runs in three rounds,
each a bounded job under every member's own identity:

1. proposing: each invited member and the convener writes ONE typed product
   for ONE door (script, soul, role, form, experiment, code, spawn), without
   seeing the others' drafts, or declines.
2. reviewing: each contributor, and an adversarial reviewer, judges the
   others' proposals `sound` or `flawed`, blind to the other reviewers. A
   critique is final. A `sound` with a stated reason of at least 20 characters
   is a sign-off on exactly those bytes.
3. converging: the convener finalizes one proposal as written, or a merge. The
   product then goes to its door, and the door's governance decides it. The
   workshop itself decides nothing.

Actions:

- `convene` with `trace` and `note` (why a group). You must hold the claim on
  the trace, or it must be unclaimed. The reply names who was invited and why.
- `contribute` with `workshop`, `summary` and `product` (`{door, ...that
  door's fields}`). The product is checked by its door now; a refusal says what
  to fix. A second contribute replaces your first.
- `decline` with `workshop` and `why`. Finding nothing is information.
- `critique` with `workshop`, `proposal`, `verdict` (`sound` | `flawed`) and
  `note` (the field or line the verdict rests on). `flawed` needs a note of at
  least 20 characters.
- `finalize` with `workshop` and `proposal` (an id) or `product` (a merge), and
  `summary`. The convener only.
- `read` with `workshop` returns the record as you may see it now.

Every refusal names the round the workshop is in and the call open to you now.
Your identity comes from your job context; you cannot act as anyone else.
