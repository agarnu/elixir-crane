---
id: verify
type: tool
tags:
  - non-llm
  - evaluation
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.Verify
votes: {}
agency_votes: {}
---

Runs a deterministic, non-LLM check and records the pass/fail result against
an actor's domain credibility, the same credibility record `evaluate` feeds.
Use it instead of `evaluate` whenever the thing being checked has an
objectively correct answer (did the file get written, is the service up, did
the command succeed) rather than something that needs judgment.

Give `check`, `actor_id` (whose credibility the result updates) and `domain`
(the capability being verified), plus the field the check needs:

- `file_exists`: `path`
- `process_running`: `name` (process name or pattern)
- `http_ok`: `url`
- `shell_exit_0`: `command` (runs via the shell_exec tool)
- `still_fresh`: `verified_at` (ISO 8601 timestamp), optionally
  `max_age_seconds`

Optional `timeout_ms` applies to `http_ok` and `shell_exit_0`.
