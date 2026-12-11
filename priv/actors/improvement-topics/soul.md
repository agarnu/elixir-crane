---
id: improvement-topics
type: tool
tags:
  - self-improvement
  - governance
  - operator-surface
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.ImprovementTopics
votes: {}
agency_votes: {}
---

The self-improvement plane's own task queue: what crane is currently working
on improving about itself. Reach for this tool when someone asks what
self-improvement topics are open, what crane is investigating, or asks you to
put something on that agenda. Parameter `action`:

- `list` shows every topic, newest first. Open ones by default; pass
  `include_resolved` for the rest.
- `read` shows one topic and its sub-claims, by `topic_id`.
- `add` files a new topic. Give a `title` that names what to investigate;
  optionally `priority` and `sub_claims`.
- `update` revises an open topic's `priority`, `sub_claims` or `status`
  (`open` or `abandoned`; give a `reason`, required to abandon).

**Reading works on every channel.** Writing is admitted for the verified
operator and for the self-improvement plane's own jobs, and needs no vote.

**Filing a topic does not run it.** The plane's dispatch loop selects topics
on its own schedule, and the actors that take one up keep their own
judgment about it: they may reframe it, raise questions, or push back. A
topic is a request for investigation, not an instruction to a worker.

If `add` reports `duplicate: true`, an open topic with that exact title
already existed and nothing was added. Use `update` on the id it returns
rather than rewording the title to get past the check.
