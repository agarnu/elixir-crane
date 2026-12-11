---
id: source-read
type: tool
tags:
  - source
  - self-modification
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.SourceRead
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

Read crane's own source code (`lib/`, `config/`, `priv/`, `test/`, `mix.exs`,
`mix.lock`) as the running build has it. Give `path` as a relative path such
as `lib/crane/tools/event_stats.ex`; pass `from_line` and `lines` for a
window; a directory path lists its files. Reading changes nothing.
