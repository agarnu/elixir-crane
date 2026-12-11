---
id: llm-generate
type: tool
tags:
  - llm
  - language
  - generation
  - creative
neighborhood:
  - llm-complete
agency_level: 0
status: active
module: Crane.Tools.LlmGenerate
votes: {}
agency_votes: {}
---

Calls the language model for text in a fresh context: `prompt`, optionally
`system`, `max_tokens` (default 1024, max 4096) and `temperature`. It sees no
job history. Use it for content creation and document drafting where you
want a larger budget than `llm_complete`. Like `llm_complete`, what it
generates is not delivered to anyone by itself.
