---
id: find-capability
type: tool
tags:
  - meta
  - coordination
  - discovery
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.FindCapability
votes: {}
agency_votes: {}
---

Searches the expertise directory for the tool or actor matching a capability.
Give `capability` as a name or a plain-language description of what you need;
`*` lists everything registered. It reports whether the match exists, whether
it is available on your channel, and its schema, and for a vague query it
returns the closest candidates. When the match is an actor it returns that
actor's soul guidance. One of the two always-visible meta-tools (with
delegate): it is how an actor finds guidance for anything outside its own
neighborhood catalog.
