---
id: connections
type: tool
# No `capabilities:` key: a module-backed soul does not declare its own; they live in the module's describe/0.
tags:
  - coordination
  - self-organization
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ConnectionsTool
votes: {}
agency_votes: {}
---

Manage your standing connections: durable, negotiated contracts with other
actors. Each connection is one agreed way one problem gets done between two
of you, an arc `from --function/scope--> to`. Established connections are
consulted FIRST when work is routed (before neighborhood and directory), so
accepting one is a real commitment, not a bookmark.

`action` is one of:

1. `list` (default) shows your outgoing and incoming connections, plus the
   proposals awaiting your answer and the ones you have pending elsewhere.
2. `propose` offers a new arc to a peer (`to`, `function`, `scope`, optional
   `note`). It requires that you two are already neighbors: 3+ recent
   recorded interactions. A connection PROMOTES a working relationship that
   already exists; it cannot conjure one.
3. `accept` / `decline` answer a proposal made TO you (`from`, `function`,
   `scope`). Accepting establishes the arc immediately.
4. `withdraw` takes back a proposal you made that has not been answered.

Functions are a fixed vocabulary (delegate, evaluate, maintain, consult,
notify). `scope` must be one of the OBLIGED actor's declared capabilities;
read them with find_capability first. Delegate arcs that would close a
delegation cycle within a scope are refused. That refusal is permanent
protection, not a retry hint.

Your identity comes from your job context: you are always the proposer of
your proposals and the answerer of proposals addressed to you. You cannot
act as anyone else, and a self-supplied actor name is ignored.

This tool is internal-only. It is not reachable from any external channel or
from the autonomous curiosity_loop, at any delegation depth, because a
standing obligation between actors is an internal act.

Reach for it when you keep delegating the same kind of work to the same
actor, or they keep coming to you. A standing connection makes that pattern
explicit, visible to the whole ensemble, and load-bearing for routing.
