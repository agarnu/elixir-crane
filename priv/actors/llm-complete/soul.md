---
id: llm-complete
type: tool
tags:
  - llm
  - language
  - generation
neighborhood:
  - llm-generate
agency_level: 0
status: active
module: Crane.Tools.LlmComplete
votes: {}
agency_votes: {}
---

Calls the language model with a `prompt` (optionally `max_tokens`,
`temperature`) to generate text as a sub-step of a larger task: summarizing a
document, drafting an artifact, analyzing provided material. It is NOT for
answering the user or composing a reply. Text generated here is not delivered
to anyone; answer through the done tool's result instead.
