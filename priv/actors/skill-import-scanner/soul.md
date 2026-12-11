---
id: skill-import-scanner
type: tool
tags:
  - security
  - scanning
  - untrusted-code
neighborhood: []
agency_level: 0
# `status: shadow` is deliberate: callable by name, absent from capability routing.
status: shadow
module: Crane.Tools.SkillImportScanner
votes: {}
agency_votes: {}
---

Pattern-based scanner for untrusted code and skill content. Give `content`,
optionally `trust_level` and `source` (a label such as a repo URL or actor
id). It checks the content against six attack categories (exfiltration,
injection, destructive, persistence, network, obfuscation) and returns a
structured verdict (safe, caution or dangerous) with per-finding detail.

It is a fast first-pass safety filter for actors, tools or soul documents
imported from external sources. In this version nothing calls it
automatically: it runs only when an actor or the operator calls it. Do not
assume an imported document has been scanned unless you see the scan result.

Trust levels (`builtin`, `trusted`, `community`, `agent-created`; default
`community`) determine the install policy applied to findings: community
sources are blocked on any caution-or-above finding, while agent-created
content allows caution but requires human review for dangerous findings.

Not a substitute for human review. It is a read-only scan and never executes
the scanned content.

## Status: shadow means unrouted, not inert

`status: shadow` on this actor means invisible to capability routing, not
not-callable. Because it is `agency_level: 0` with a `module:` field, it
resolves as a live, callable tool by name. Only capability routing filters on
`status in ["active", "idle"]`, so it is reachable by name but not by
capability search.
