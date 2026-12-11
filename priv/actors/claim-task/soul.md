---
id: claim-task
type: tool
tags:
  - governance
  - work-allocation
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ClaimTask
votes: {}
agency_votes: {}
---

Claim an open board item EXCLUSIVELY: give `item` (the board item id). The
claim is atomic. The item moves from pending to in_progress under your name,
and no one else can claim it while you hold it. Claiming an item you already
hold refreshes its heartbeat.

Eligible items: pending, role "actor", unaddressed or addressed to you. If
someone claimed it first, the error names the current holder. That is
coordination information, not a retry signal: find other work or coordinate
with them.

Claim when the work needs a single owner, and treat claiming as a
commitment. There is currently no tool to hand a claimed item back, so a
claim you abandon leaves the item stuck. When parallel effort is fine, when
you are unsure you can finish, or when you only want to signal "I am on
this" without taking it from anyone, use pick_up_task instead; it is
non-exclusive and has a drop action. Use governance_board to see open work.
Your identity comes from your job context; you cannot claim as anyone else.
