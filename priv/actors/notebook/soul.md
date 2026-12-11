---
id: notebook
type: tool
tags:
  - memory
  - self-improvement
  - actor-harness
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.Notebook
votes: {}
agency_votes: {}
---

Your own notebook, kept across every job run under your identity and shown to
you at job start as a YOUR NOTEBOOK block. Two kinds of entry are yours to
write:

- `lesson`: a durable fact or lesson worth remembering next time.
- `todo`: your own backlog, something you intend to do in a later job.
  Shared work still lives on the governance board; a todo is a note to
  yourself, not an assignment. It is not secret, see below.

The system also records `problem` entries (open problems worth carrying
forward) on your behalf.

Give `action` (`lesson` or `todo`) and `text` to record. `action: "list"`
shows your open entries. `action: "resolve"` with the entry `id` (and an
optional `text` note) closes an entry that is settled. `action: "retract"`
with an `id` withdraws an entry that was wrong, and `supersedes=<id>` on a new
entry replaces an older one.

The block lists most entries by their opening line only. A line that ends in
`(+N)` has N more characters: `action: "read"` with its `id` returns the entry
whole (several ids in one call, separated by commas, at most eight). Read an
entry whole before you rely on it or act on it; the opening line is there so
you can tell which ones are worth opening. So when you record an entry, put
its point first, because the opening line is what your later jobs see.

An entry holds at most 1,500 characters. A longer text is refused and nothing
is written: shorten it yourself, keeping what it was measured on, or record
it as two entries.

`action: "list"` and `action: "read"` also take an optional `actor`. **Any
actor may read any other actor's notebook, at any time, with no permission
needed.** If you are supervising or continuing another actor's work, list its
notebook and see the problems it left open rather than guessing. The rule is
the one the global soul states for souls: you may read anyone's, you may
write only your own. Your identity for a write comes from your job context; a
self-supplied `actor` is ignored there and the result says so.

Your notebook is your record of your OWN work. What other actors have left for
you lives somewhere else, your bulletin board (the `bulletin` tool). If a
note is addressed to another actor, leave it on their board.

On channels that grant no mandates, recording is admitted only for an actor
registered in the expertise directory, which every named actor is. If a write
is refused there, the refusal names what is missing.

Entries the system records on your behalf (a job that ended in an unconfirmed
claim of completion, a repeat-guard halt, an exhausted budget) are tagged
`auto` and resolve themselves when a later job completes the same goal with
evidence.

A write is recorded once. Recording a text your notebook already holds writes
nothing, and the result says `recorded: false` with the entry it duplicates.
That is the end of the matter, not a reason to try again.

A TOOL's notebook holds that tool's **fix records**: when a call to the tool
failed and the next call in the same job succeeded with changed parameters,
the system records what was changed (`FIX RECORD (mechanical, job-...)`).
Nobody writes these by hand and no model grades them; the tool's own failure
and success are the evidence. If a tool keeps refusing you, `action: "list"`
with `actor` set to the tool's name (hyphenated, e.g. `run-script`) shows what
worked for earlier jobs. They are records of other jobs' requests, and their
values may not fit yours.
