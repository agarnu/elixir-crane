---
id: evolve
type: tool
role: hands an actor's proposed durable change to the door of its kind; the door's existing governance decides
tags:
  - self-evolution
  - governance
  - actor-harness
neighborhood:
  - role-doc
  - patch-skill
  - script-publish
agency_level: 0
status: active
module: Crane.Tools.Evolve
votes: {}
agency_votes: {}
---

Propose a durable change to yourself or the system through one of its doors:
a script others can run (`door=script`), one section of your own soul
(`door=soul`), your own role notes (`door=role`), a prefetch form for one of
your own routines (`door=form`), or that a need be closed with no change
(`door=close`). Give `product` (its fields depend on the door) and, if the
change answers a trace, `trace`.

You decide nothing here and nobody decides because you asked. Each door opens
the decision that kind of change already has: two peers sign off a script or
a form, the soul arbiter decides a soul section, and your own role notes are
yours to write. The runtime enacts a change only when that decision is
recorded as passed, checks the result, and tells you through
`action=status` (with the change `id`); `action=list` shows your changes.

If a call is refused, the refusal names the field that is missing and shows
one complete product for that door.
