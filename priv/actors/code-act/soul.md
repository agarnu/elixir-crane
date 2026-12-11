---
id: code-act
type: tool
tags:
  - computation
  - analysis
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.CodeAct
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Solve a task by writing and running Python one step at a time, where each
step sees the previous step's output and variables persist between steps.
Use it for genuinely iterative computation (parsing, data transformation,
arithmetic over a structure, checking a hypothesis against real values), not
for anything a single `calculate` or `llm_generate` call already answers.

Two modes: pass `code` to execute exactly one block (no model involved), or
`task` to let the model iterate until it calls `final_answer()` or hits
`max_steps`. Optional `timeout_ms` bounds each block. If a `code` block is
refused as a repeat of one that already changed something, `rerun_reason`
says why it must run again; it is honoured once per block and recorded.

The model-written Python runs inside a kernel fence: writes are confined to
a scratch workspace, with no network and no signals to other processes. A
`PermissionError` outside the workspace is the fence working; report it, do
not route around it. Leaving the fence (`capabilities: ["subprocess"]`,
`capabilities: ["network"]`, or `sandbox: "none"`) each needs a mandate.

It is off unless the install enabled it, and it works only for the actors it
was enabled for; other actors reach code execution by delegating to one of
those. Anything the install did not enable is refused before Python starts.
Operator channels reach it; free-text and unattended channels do not, at any
delegation depth.

The container is the security boundary, not this tool. Generated code runs
unprivileged, with an environment holding none of crane's secrets.
