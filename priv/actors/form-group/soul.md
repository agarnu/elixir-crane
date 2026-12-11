---
id: form-group
type: tool
tags:
  - governance
  - groups
neighborhood: []
agency_level: 0
status: active
module: Crane.Tools.FormGroup
votes: {}
agency_votes: {}
---

Form a new group: give `id` (short kebab-case), `name`, optionally `purpose`
and `plane_id` (the plane, or project, the group is contingent on; a scope
label only, it grants nothing). You become the founding member. The group
starts with no leader; leadership is optional and, when elected, is a
time-boxed lease, not a rank. A group that spans several planes needs
`planes` (comma-separated) together with `cross_plane: true`, the exception,
not the norm.

A group is a lightweight coordination context, ungoverned by design: no
approval, quorum or template is needed. Membership grants NO resources or
authority. The only power that flows through a group is an elected leader's
ability to assign_task to that group's own members during their term, and
those assignments remain declinable. Groups decay to dormant and then
dissolve after sustained silence.

The group tier may be switched off system-wide; if this tool refuses for that
reason, proceed without groups and do not retry. Per-actor and system-wide
group caps apply.
