---
id: claim-trace
type: tool
tags:
  - governance
  - work-allocation
  - propagation
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ClaimTrace
votes: {}
agency_votes: {}
---

Take an open trace (a need crane wrote down and nobody has acted on yet: a
capability gap, an unanswered question, a standing request, an item
addressed to an actor, a systemic failure): give `trace` (its id). Claiming
marks it yours, and nobody else is offered it or shown it meanwhile. If
someone claimed it first, the error names the holder. That is coordination
information, not a retry signal.

The holder ends it one of three ways:

- `action: "close"` with `resolution` (what you did) and `evidence` (an id,
  a path, an event). This is a request, not a close: the runtime checks at
  the end of your job whether the job had an effect, and only then closes
  the trace. Do not close a trace you did not act on.
- `action: "pass_on"` with `to` (an actor id) and `why`, when someone else
  is the right holder. They are offered it next, and you are marked as
  having tried. A refusal names why `to` cannot hold it.
- `action: "release"` with a `note`, and `found_nothing: true` when you
  looked and there is nothing to do, hands it back. The trace keeps the
  mark, so you are not shown it again and the next holder sees that someone
  looked.

It is live only where it is enacted (the operator-side channels and the
`activation` channel, whose jobs are each claimed for one trace); elsewhere
it answers "not enacted" and writes nothing. Your identity comes from your
job context; you cannot act as anyone else.
