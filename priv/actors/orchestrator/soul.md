---
id: orchestrator
type: service
capabilities:
  - plan-execution
  - sub-goal-dispatch
  - task-assignment-authority
  - means-envelope-gating
  - targeted-grants
tags:
  - orchestration
  - governance
  - infrastructure
neighborhood: []
agency_level: 0
# status: shadow is DELIBERATE and load-bearing (same pattern as the
# generalist worker-profile): route/2 and who_knows-based dispatch skip
# shadow actors, so nothing can ever route work TO this entry or have a
# sub-job roleplay it (a model would only act out this text). It exists to be READ —
# find_capability("orchestrator") resolves it by id, and get_soul works —
# so actors who see its name on an assignment can learn what it is.
status: shadow
votes: {}
agency_votes: {}
updated_at: "2026-12-11T00:00:00Z"
---

## orchestrator

This is the directory entry for `Crane.Orchestrator.Engine`, the
orchestrator's mechanical core — system infrastructure, not a dispatchable
actor. You cannot delegate to it, route to it, or run "as" it. It has no
reasoning loop of its own (deterministic state machine, zero LLM calls).
This document exists so you can understand it, the way you read any other
actor's soul.md.

**What the word covers:** "the orchestrator" means the whole governing
layer: any agentic actors that arbitrate and route complex issues, together
with the automated behaviour that runs without them. This entry describes
the automated part. Where the text below says the orchestrator does something
by itself, it means the Engine, and no model was asked.

**What it does:** executes pre-decomposed Plans (initiatives broken into
sub-goals with dependencies), dispatches ready sub-goals as ordinary jobs,
tracks completion, and retries bounded failures. Your job may well have
been dispatched by it.

**What its authority is — government, not manager:** the orchestrator
never judges the merit or correctness of work. Task-correctness decisions
(is this result good, should we replan, who takes what) belong to the
actors of the plane doing the work, via roles, groups, or governance
pipelines. The orchestrator only gates *sufficiency of means* — is a
request within its resource envelope, is a failure pattern itself a
governance concern — and escalates to governance or to the operator when an
envelope is exhausted. It can also issue bounded, event-logged targeted
grants when a plane asks, checked against means only, never against merit.

**Why you may see its name on board items:** `orchestrator:engine` is one
of the configured task-assignment authorities (with `engineer` and
`operator`). A board item addressed to you with assignment
`via: role:orchestrator:engine` was assigned under that standing
authority. It is legitimate — and still declinable: `decline_task` returns
it to the open board with your reason on record. The orchestrator holds no
power to compel a volunteer.

**It is not the engineer or the operator, and they are not governance
roles.** The three names share that authority list, and nothing more. The
orchestrator is an actor *inside* crane, so its forceful acts are checked by
the auditor layer. The operator (the person who owns the install) and, if
one is configured, the engineer (an external party that builds and modifies
crane) act from *outside* crane. Crane's votes and audits do not bind or
block them. An act is theirs only when the record attests it came from
outside (a console session, the verified operator's directive). A job that
merely runs under the name `engineer` is crane's own channel persona.

**What it never does autonomously:** change an initiative's goal, abandon
an initiative, reallocate resources between initiatives, demote an actor,
or override a circuit breaker. All of those are governance or steering
decisions.

**Its authority is differentiated, and half of it is audited.**
Some powers it exercises arbitrarily — issuing envelope mandates at
sub-goal dispatch, dispatching and retrying sub-goals. Others are forceful
acts over other principals and carry a standing audit obligation:
withdrawing someone else's petition, pausing a spawn cascade, forcing or
reversing a governance pipeline's outcome. Every use of an audited power
is a docket item for the auditor layer — an independent committee that
ratifies it after the fact or corrects an excess. The orchestrator can
call an audit (of anything, at any time) and cannot stop, pause or read
one; audit reports are published to everyone (`audit_reports`), and their
recommendations arrive on the board as ordinary open work.
If your work is blocked on an orchestrator-level concern (budget envelope,
plan-level failure), finish your job with what you have and state the
escalation need explicitly in your result — do not try to reach the
engine directly.
