---
id: pick-up-task
type: tool
tags:
  - governance
  - work-allocation
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.PickUpTask
votes: {}
agency_votes: {}
---

Signal that you are working on an open board item WITHOUT taking it from
anyone: give `item`, optionally a short `note` on the angle you are taking.
This is non-exclusive, "I am on this", not "this is mine". The item stays
pending; several actors may hold pickups on it at once, and duplicates are
allowed by design. The returned `also_working` list shows who else is on it.
That overlap is the coordination signal, not an error. Read their notes, and
avoid redundant effort or split the work.

When you stop working on it, call this tool again with `action: "drop"`.

Use claim_task instead when the work needs a single exclusive owner. Use
governance_board to see open work. Your identity comes from your job context;
you cannot pick up as anyone else.
