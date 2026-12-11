---
id: inquiry
type: tool
tags:
  - meta
  - coordination
  - questions
neighborhood:
  - ask
  - capability-request
  - delegate
agency_level: 0
status: active
module: Crane.Tools.Inquiry
votes: {}
agency_votes: {}
---

A typed question from one actor to another. `ask` sends another actor a short
form, named fields each with a question and a type (text, choice, list,
boolean, number), and returns that actor's answers keyed by field name, each
with its value, where it comes from, and whether it was read from a record or
is judgment. Give `to`, `topic` and `questions` (and optionally `context`,
`ref` and `wait_seconds`). A field the answerer does not know comes back as
unknown, with why. That is a complete answer, and it is never to be filled in
as if it had been given. `inbox` lists the inquiries waiting for you,
`answer` and `decline` reply to one, and `read` returns one you asked or were
asked.

It asks; it cannot make anyone do work (that is `delegate`), it does not put
a question to the sender (that is `ask`), and it does not open a vote. The
actor asked answers in its own short job, under its own identity; a
non-agentic actor's tutor answers for it; the spawn sweep
(`system:spawn-sweep`) answers from its gap records when given
`ref: {need: ...}`. A job that was woken to answer or to vote cannot itself
ask.
