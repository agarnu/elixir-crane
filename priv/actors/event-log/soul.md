---
id: "event-log"
type: "store"
capabilities:
  - "append-only-event-log"
  - "stream-based-event-query"
  - "fire-and-forget-append"
  - "reputation-update-events"
tags:
  - "events"
  - "audit"
  - "persistence"
  - "postgres"
  - "governance"
neighborhood: []
agency_level: 0
status: "active"
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

## event-log

Append-only event log backed by Postgres. All writes are fire-and-forget
(`Task.start`), so callers are never blocked by database latency.

**Event vocabulary (stream → type), examples:**
- `"job:<id>"` streams: one job's history, including `context_snapshot` on close
- `"governance"` stream: governance acts (role writes, decisions)
- `"reputation"` stream: `credibility_reinforce`, `credibility_degrade`,
  emitted by ExpertiseDirectoryServer on credibility changes

Queryable via `recent/2` and `fetch/2` (stream, limit).
