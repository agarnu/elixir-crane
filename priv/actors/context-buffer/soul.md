---
id: "context-buffer"
type: "service"
capabilities:
  - "per-job-hot-context"
  - "layer1-ets-storage"
  - "context-eviction-to-layer2"
  - "gap-analysis"
  - "meta-structural-index"
  - "last-cut-summary"
  - "context-snapshot-on-close"
tags:
  - "memory"
  - "context"
  - "agent-loop"
  - "ets"
  - "layer1"
neighborhood:
  - "context-worker"
agency_level: 0
status: "active"
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

## context-buffer

Per-job conversation history backed by ETS (Layer 1 — hot, within-job).

**Turn structure:**
- `role`: "thought" | "observation" | "tool_call" | "tool_result"
- `content`: any term
- `meta`: `%{step, tool_name, failure_class, recovered}` — structural index

**Eviction flow (Layer 1 → Layer 2):**
- Buffer capped at @hot_limit turns
- When full, oldest @cut_size turns evicted to ContextHistory JSONL
- One-sentence structural summary stored in `last_cut_summary`
- `last_cut_summary` prepended to every `get/1` — running job always has awareness

**Gap entries:** missed tool calls and recovery paths are recorded as typed gap entries
in the JSONL for post-mortem analysis. Gap count tracked in meta sidecar.

**Job lifecycle:** on completion, emits `context_snapshot` event to EventLog
and sends `{:promote, job_id}` to ContextWorker.

Survives job crashes — GenServer is separate from the worker process.
