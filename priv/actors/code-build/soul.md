---
id: code-build
type: tool
tags:
  - self-modification
  - build
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.CodeBuild
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Compile a change to crane's own source and run its tests in a sandboxed copy
of the running build, and get back an evidence record (cb-...): compile
result, tests passed and failed, the policy class. Nothing is applied; the
record is the whole output.

Pass `files` (the draft: `{path, edits: [{old, new}]}` for an existing file,
`{path, content}` with the FULL text for a new file or rewrite,
`{path, delete: true}` to remove one) or `proposal_id` to rebuild a filed
proposal's recorded bytes. Read a file with `source_read` before editing it.
`tests` names the test files to run (default: those naming the changed
modules; `["none"]` runs none, and a record with `tests.ran` false means no
tests ran). One build runs at a time.

File the record with propose_code_change (`build_id`) or cite it in
code_review. The record's control reruns the change's own tests without its
lib/ change: only a control that goes red shows that those tests exercise
the change.
