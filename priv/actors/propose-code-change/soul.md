---
id: propose-code-change
type: tool
tags:
  - governance
  - self-modification
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ProposeCodeChange
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Propose a change to crane's own source: any file under `lib/`, `priv/`,
`config/`, `test/`, `firewall/`, `broker/`, `docs/` or the Containerfile,
security and governance modules included. `action` is `propose`, `withdraw`,
`status` or `list`. Filing opens the ratification vote (strong majority); a
passed vote still needs the operator's own ratification, and a ratified
proposal is built into the NEXT image by the operator. Nothing in this
running system changes when you call it: say what should change and why, and
let the process run.

For `propose`, give `title`, `rationale` (why, what it changes, what it must
not break; at least 20 characters) and `files`. Change an existing file with
`edits` (exact, unique old text to new text), not the whole file; send full
`content` only for a new file or rewrite. Attach the `build_id` of your
code_build record of these exact files as the evidence.

Name the tracked item the change answers in `need` (a job id, a board item, a
topic id, a trace id or an evolution change id). If the change adds a slice,
take or split call to a `lib/` file, say what it cuts and why in
`declares: {"cuts": "..."}`. For a grader change (report_check,
verification_gate, done_status, reply_audit, cycle_grounding, trigger_grade),
name a real passing and a real failing case in `replay: {"pass": id, "fail":
id}` and carry their fixtures under `test/fixtures/`. The gates on the record
are computed from these and from the build; they are shown to the voters and
refuse nothing.
