---
id: run-script
type: tool
tags:
  - computation
  - scripts
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.RunScript
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Run a PUBLISHED script by name under the kernel sandbox. It is the reusable
form of what `code_act` runs once. Give `name` (optionally `owner`, the
publishing actor; `args`; `timeout_ms`). The script writes only under the
write workspace (`/data/artifact-features`, `/tmp`), with no `/proc`, `/sys`
or `/run`, no network, no signals to other processes and no new privileges.
The file is re-hashed before every run and refused if it is not the bytes that
were published.

`action: "list"` shows what is published and by whom. Pass `runtime` only for
a non-python script, and it must match the publication. To create a script,
write a draft and publish it with `script_publish`.
