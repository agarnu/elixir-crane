---
id: patch-skill
type: tool
tags:
  - meta
  - skill-forge
  - versioning
neighborhood:
  - skill-forge
agency_level: 0
status: active
module: Crane.Tools.PatchSkill
votes: {}
agency_votes: {}
---

Edits the markdown BODY of an actor's soul.md (its `##` sections of guidance
prose) on a versioned branch through skill-forge: fork, patch a section you
own, propose merging to stable or demoting stable. It never mutates the
stable branch directly. It cannot change code (no tool's behaviour, params,
routing, ports or models) nor soul front matter (capabilities, model_profile,
module); a tool's soul.md is documentation only. `action` is one of `fork`,
`patch`, `propose_merge`, `propose_demote`, `list_sections` (shows the
editable sections), `author_from_reference` or `propose_review`. Neighborhood-
scoped: only actors bonded with skill-forge (or reaching it via
find_capability/delegate) see it in their catalog.

## propose_review: a draft change to your own soul, decided by one arbiter

An agentic actor (agency_level 1 or more) may put ONE section's draft change
before the soul arbiter in a single call: `action=propose_review`, with

- `actor_id`: your own id, or an actor with no agency, which cannot propose
  for itself. Never another agentic actor, which speaks for its own soul.
- `section`: an existing `## ` header, or `"# Heading > ## header"` where the
  header repeats.
- `content`: the full proposed text of that section, at most 6,000
  characters. A longer draft is refused, never cut.
- `why`: one or two sentences.
- `evidence`: job ids and/or your own notebook entry ids; at least one must
  resolve.

`patch_type=remove` proposes retiring the section instead. One open review
per proposer at a time.

Who decides: the configured arbiter seat (`critic`), else its deputy
(`doubt`), never you and never the actor whose soul it is, else the operator.
The arbiter is woken with the proposal and reads it whole with
`pipeline_read`: the section's current text and your draft, plus facts the
code computes (the skill scan, the size change, what a prompt will really
serve, and which of your evidence ids resolved). An assent merges the draft
into the soul automatically, as an audited act; a dissent drops the branch.
Either way you are told in your notebook. A merged change is protected: an
upstream soul text that would erase it is held, not adopted for you.
