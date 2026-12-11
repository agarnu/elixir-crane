---
id: vendor-model
type: tool
tags:
  - non-local
  - costs-money
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.VendorModel
votes: {}
agency_votes: {}
---

Calls a configured model provider directly (an OpenAI-compatible
`/chat/completions` wire), against a profile and model the caller chooses.
Give `prompt`, and optionally `profile` (a configured provider profile;
default `default`), `model` (an exact model id, or a tier placeholder the
install defines; when omitted the install's own weighting picks one),
`max_tokens` (default 4096) and `temperature` (default 0.5).

Use it only when a task needs a SPECIFIC provider model or profile. For an
ordinary sub-step completion, `llm_complete` and `llm_generate` remain the
default. They follow the install's own routing: the local backend where one is
up, the metered provider chain otherwise. On an install with only a remote
provider they are neither free nor free of third-party data exposure.

It fails closed. The profile's connection settings must be configured, and the
dedicated vendor circuit breaker (disarmed by default, separate from the budget
that guards the local model) must be explicitly armed, because this tool spends
real third-party API budget. A refusal from either is the answer; do not retry
around it. Use it sparingly.
