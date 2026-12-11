---
id: "context-index"
type: "store"
capabilities:
  - "vector-similarity-search"
  - "bm25-full-text-search"
  - "structured-filter-query"
  - "typed-edge-graph"
  - "bitemporal-validity"
  - "chunk-ingest"
  - "cross-job-retrieval"
  - "hnsw-index"
tags:
  - "memory"
  - "rag"
  - "retrieval"
  - "postgres"
  - "pgvector"
  - "layer3"
neighborhood:
  - "context-worker"
agency_level: 0
status: "active"
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

## context-index

Layer 3 context index — cold storage for promoted Layer 2 chunks via Postgres.

**Search modes:**
- Vector similarity: cosine via pgvector HNSW index (vector(768), inner product ops)
- BM25 full-text: tsvector on summary field
- Structural filters: tools, failure_classes, job_id, time window, chunk_type
- Typed edge traversal: shares_tool / shares_failure / sequential / same_job

**Write pattern:** two-phase (validate in-memory, write in single transaction).
Idempotent on chunk_id — re-ingest updates metadata, no duplicates.

**HNSW parameters:** M=16, ef_construction=128, ef_search=100 (defaults).
Chunks without embedding fall back to BM25 only.

Bitemporal validity fields (valid_from / valid_until) enable historical queries.
Consolidation version tracked per chunk for audit.
