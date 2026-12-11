---
id: script-publish
type: tool
tags:
  - scripts
  - governance
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ScriptPublish
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Publish a draft script from the write workspace (`script-drafts/<you>/`) as a
named, hash-pinned script any actor can call through `run_script`. Give
`name`, `path` (the draft's absolute path), and optionally `runtime`
(python, sh or perl; default from the extension) and a one-line `description`.
The publication needs a `script_publish` mandate: two peer sign-offs, keyed on
the script's name and sha256 (the refusal message gives you the sha256).
Publications are never overwritten; a new version is a new name.
