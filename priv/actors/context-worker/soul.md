---
id: "context-worker"
type: "service"
role: ingests and consolidates memory/context records into the store (a background service)
capabilities:
  - "layer2-to-layer3-promotion"
  - "context-chunk-ingestion"
  - "embedding-index-write"
  - "jsonl-to-postgres-promotion"
  - "typed-edge-building"
  - "async-consolidation"
tags:
  - "memory"
  - "context"
  - "rag"
  - "consolidation"
neighborhood:
  - "embedding-server"
  - "context-index"
agency_level: 1
# Every agency_level-1 actor is curiosity-eligible, infrastructure included.
# Revisit if real :active-mode usage shows infra or shadow-routing actors
# originating noise.
curiosity_eligible: true
status: "active"
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

## context-worker

Async consolidation worker that promotes Layer 2 (ContextHistory JSONL) chunks
to Layer 3 (ContextIndex Postgres) after job completion.

**Promotion flow:**
1. Receives `{:promote, job_id}` cast from ContextBuffer on job close
2. Reads all JSONL chunks from ContextHistory for the job
3. Calls `EmbeddingServer.embed_document/1` on each chunk summary
4. Calls `ContextIndex.ingest/1` per chunk (idempotent on chunk_id)
5. Builds typed edges between chunks

Runs in background via `Task.start/1` — never blocks the calling job.
Soft-fail on embedding: chunk ingested without embedding if model unavailable.
