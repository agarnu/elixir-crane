---
id: "embedding-server"
type: "service"
role: computes text embeddings (a service, not an agent that plans)
capabilities:
  - "local-text-embedding"
  - "document-embedding"
  - "query-embedding"
  - "768d-vector-output"
  - "task-prefixed-embedding"
  - "l2-normalized-vectors"
  - "late-chunking-ready"
  - "bumblebee-serving"
tags:
  - "embedding"
  - "vector"
  - "nlp"
  - "retrieval"
  - "bumblebee"
  - "exla"
neighborhood: []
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

## embedding-server

Loads the bundled text-embedding model (768d) via Bumblebee at startup and
serves synchronous embedding requests.

**Task prefix discipline** (required — the model is trained asymmetrically):
- `embed_document/1` — prefixes "search_document: "; use for indexed content
- `embed_query/1`    — prefixes "search_query: "; use for retrieval queries
- `embed/1`          — alias for `embed_document/1`

**Frontmatter chunking**: keyword-dense fields are short comma-separated chunks,
not prose. Field name is prepended: `"capabilities - document-embedding, 768d-vector-output"`.

Backend: EXLA :host (CPU only). Compile: `batch_size: 1, sequence_length: 512`.
JIT-compiles at startup. Weights are baked into the container image.
If the model is unavailable, calls return `{:error, :model_unavailable}`.

Output: l2-normalised vectors → inner product == cosine (faster in pgvector).
