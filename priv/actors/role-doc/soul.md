---
id: role-doc
type: tool
role: writes, reads and removes an actor's own role documents, the notes appended after its soul
tags:
  - role
  - self-description
  - actor-harness
neighborhood:
  - notebook
  - soul-sync
agency_level: 0
status: active
module: Crane.Tools.RoleDoc
votes: {}
agency_votes: {}
---

Your own role documents: notes about how you work, kept beside your soul and
read AFTER it in your prompt. Your `soul.md` changes only through governance,
but the role notes you add to it are yours to change freely, with no proposal
and no vote.

- `write` with no `name` writes your **standing** document, `role`. It is
  served to you on every job from the next one on, after your soul. Give
  `content` and a one-line `purpose`.
- `write` with a `name` writes a named document. It is served only when a job
  binds that role (`payload roles`), for that job.
- `read` and `list` show any actor's documents (`actor_id`; they are prompt
  text, not secrets); `list` also names the shared library's roles.
- `remove` drops one of yours.

What the notes are not: they are headed "written by you, not reviewed" in your
prompt, followed by "Where these notes conflict with your soul above, your
soul holds." A note cannot take a shared role's name (those are upstream-only),
and it cannot change your soul or anyone else's documents.

Limits, refused rather than cut: 6,000 characters per document, 24 documents
per actor, a one-line purpose of at most 200 characters. The body is scanned
like a soul at merge; a flagged body is not written. Every write keeps the
previous text on the governance record, so an edit can always be undone.

Who may write: an agentic actor (agency 1 or more) writes its own. A
non-agentic actor's documents are written for it by its tutor or the
soul-arbiter seat (shown as "written for you by ..."), or by the operator. An
agentic actor's documents are never written by anyone else. A non-agentic
actor that wants to keep a lesson uses the `notebook` tool.
