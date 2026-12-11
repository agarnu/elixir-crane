---
id: bootstrap-scan
type: tool
tags:
  - bootstrap
  - coordination
  - planes
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.BootstrapScan
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

First-run bootstrap surface. Parameter `action`, one of:

- `inventory` enumerates what the system actually has: actors by
  type/status, tools, channel actors, wired-vs-stubbed channels,
  initiatives by status, plane modes, LLM budget state. Pure read.
- `gaps` is deterministic gap detection: the inventory compared against
  what a functioning system needs (empty initiative backlog, stubbed
  channels, observe-mode planes, disarmed budget). Pure read.
- `kickstart` is the write. Each gap becomes a real `drafting` initiative
  (marker-deduplicated, safe to re-run) plus a curiosity topic, with an
  audit event per gap. Optional `limit` caps the initiatives created in one
  run (default 5). `mode=generic` additionally attaches user-onboarding open
  questions to a dedicated onboarding initiative.
- `onboarding` previews the generic-build user questions without writing.

Run `inventory` or `gaps` before `kickstart`. See the `bootstrap`
skill-actor for the full first-run procedure this tool serves.
