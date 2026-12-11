---
id: shell-exec
type: tool
tags:
  - shell
  - execution
  - system
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ShellExec
votes: {}
agency_votes: {}
---

Executes a shell `command` and returns stdout, stderr and the exit code.
Optional `timeout_ms` (default 30000, max 300000). Commands are security
scanned and dangerous ones are blocked. Use it for data processing (grep,
sort, wc, jq and the like).
