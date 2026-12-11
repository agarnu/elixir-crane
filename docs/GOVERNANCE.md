# Governance

This document explains how crane decides what a job may do and how decisions are made and
recorded. It names the file of every mechanism. For each mechanism it states whether it is **ON**,
**shipped-but-off**, or **record-only** in this version. The source of truth for those states is
`docs/COMPONENTS.md`.

Terms used throughout:

- **principal**: who a request or job acts for: the operator, the engineer, or an actor.
- **gate**: the permission check that runs before every tool call.
- **mandate**: a time-limited permission for one holder to perform one action on matching
  instances.
- **privilege**: a standing grant of an action to a holder, revocable, without expiry.
- **petition**: a request for a mandate. It opens a vote.
- **pipeline**: the record of one decision: proposal, positions, tally, enactment.
- **position**: one voter's recorded stance (`assent`, `dissent`, `abstain`) with a written
  defence.

## 1. Reach classes

Every tool declares in its manifest what it may reach (`lib/crane/tool/manifest.ex`). The reach
classes are defined in `lib/crane/permissions/reach.ex`. Each class belongs to one of four tiers:

| Tier | Meaning | Example classes |
|---|---|---|
| `open` | No effect outside the job, or reads of public directory data. | `pure`, `eventlog_append`, `registry_read`, `delegation`, `board_read` |
| `append` | Adds records; changes nothing that exists. | `board_write`, `actor_notebook`, `actor_role_doc`, `data_store_write` |
| `trusted` | Reads files or state, writes in bounded scopes, runs sandboxed code. | `filesystem_read`, `filesystem_write_scoped`, `code_exec_sandboxed`, `governance_petition`, `script_publish` |
| `locked` | Effects that can damage the install or spend without bound. | `shell`, `process_exec`, `code_exec`, `filesystem_write`, `network_egress`, `credential`, `soul_mutation`, `actor_spawn`, `governance` |

A tool's tier is the highest tier among its classes. A tool without a manifest is
**unclassified** and is denied on every gated channel. State: **ON**.

## 2. The gate

The gate is `Crane.Mandate.Gate.decide/4` (`lib/crane/mandate/gate.ex`), called by the tool runner
(`lib/crane/tool_runner.ex`) before every tool call. State: **ON**.

### 2.1 What it checks, in order

1. **Switches.** If an operator switch has turned off a reach class the call needs, the call is
   denied (`lib/crane/permissions/switches.ex`).
2. **Locks.** `Crane.Permissions.locks_for/3` (`lib/crane/permissions.ex`) lists what the call
   must satisfy:
   - explicit locks from the tool's manifest that match the call's parameters;
   - a hold on the tool, if one is set;
   - a whole-tool lock, if the channel's policy does not permit the tool.
   No locks means the call is allowed.
3. **Each lock is satisfied by one route**, tried in order:
   - the lock's tier is within the channel's ceiling;
   - the channel's actor has **standing** for the lock (`lib/crane/mandate/standing.ex`);
   - the principal holds a matching **privilege**;
   - the principal holds a matching **mandate**, and only if the channel accepts mandates.
4. After the gate, the tool runner checks **delegation depth**
   (`lib/crane/delegation/authority.ex`): how many hops of delegation a job may use for a tool.

### 2.2 Why it fails closed

The gate denies when it cannot decide:

- An unknown channel gets a zero-trust profile with ceiling `none`: every gated tool is denied.
- An unclassified tool is denied.
- If the mandate registry is unavailable, a call that needs a mandate is denied with the message
  "refusing (fail closed)".
- A call that needs a mandate but has no principal is denied.
- On a channel that does not accept mandates, a lock that no other route satisfies is denied.
- An unknown tool name never reaches a module: the tool runner returns `not_found`.

Every denial is recorded (`Crane.Mandate.Registry.note_denied`) and returned to the model as an
error.

### 2.3 Calls with no channel

The runtime's own code paths sometimes call the gate with no channel. Such a call is not
channel-gated. A locked-tier tool called this way still carries a whole-tool lock; if no mandate
or privilege matches, the call is admitted and recorded as the caller's authority
(`satisfy/7` in `lib/crane/mandate/gate.ex`). This is a deliberate exception for internal code,
not for model-chosen calls on a channel.

## 3. Channel policy: deny by omission

Each channel has a profile in `lib/crane/permissions/channel_policy.ex` (`@default_profiles`).
A profile has:

- `trust`: a label for who stands behind the channel;
- `ceiling`: the highest tier a tool may have to be allowed without a mandate;
- `mandates`: whether mandates may unlock tools above the ceiling;
- `grants`: named tools allowed regardless of tier;
- `omits`: named tools denied regardless of tier;
- `catalog_omits`: tools that are allowed but not listed in the catalogue shown to the model.

The set of tools a channel may use is computed from these rules
(`Crane.Permissions.allowed_tools/1`); it is not a hand-written list. A channel that has no
profile is treated as zero-trust. State: **ON**.

| Channel | Trust | Ceiling | Mandates | Notes |
|---|---|---|---|---|
| `operator` | operator verified | `trusted` | yes | The owner's authenticated HTTP console (`POST /operator/tasks`, `POST /channel/operator/message`); used by `./crane ask` and `./crane chat`. Same profile as the operator's chat channel, except that it may hold mandates. |
| `tasks` | external agent | `open` | no | `POST /tasks`, for an external agent that holds a token in `CRANE_TASKS_ALLOWED_TOKENS`. The installer sets no such token, so an installed node refuses this route. |
| `http` | network | `open` | no | `POST /jobs`, `POST /tools/call`. Carries no principal. |
| `mcp` | external direct | `open` | no | Off unless enabled. |
| `telegram` | external model input | `open` | no | Chat-bot, any allowed sender. Off unless enabled. |
| `telegram_operator` | operator verified | `trusted` | no | Chat-bot, sender on the operator list. |
| `engineer` | operator | `trusted` | yes | Off unless enabled. |
| `curiosity_loop` | autonomous | `append` | yes | The self-investigation loop. |
| `wake` | autonomous | `append` | yes | A woken voter. Granted only `cast_position` and `pipeline_read`; delegation and most reads are omitted. |
| `activation` | autonomous | `append` | no | A job answering a need. |
| `activation_ext` | autonomous | `append` | no | A job answering a need of external origin. The `workshop` tool is omitted. |

Consequences a reader should know:

- `./crane ask` and `./crane chat` run on `operator`. A job there may use tools up to the `trusted`
  tier without a mandate. A `locked` tool (shell commands, for example) is not closed for good: the
  job can petition for a mandate, and the petition waits for the operator (section 8). On the
  operator's chat channel (`telegram_operator`), which accepts no mandates, such a tool stays
  closed. Sub-jobs created by delegation inherit the parent job's channel
  (`lib/crane/tools/delegate.ex`), so delegating does not widen what a job may reach.
- A job on `tasks` may use only `open`-tier tools and tools granted to that channel. It cannot read
  or write files, run shell commands or run code.
- A need written from a `tasks`, `http` or `mcp` job has **external origin**
  (`Crane.Trace.channel_origin/1` in `lib/crane/trace.ex`). No self-change may be proposed for it
  (`docs/SELF-EVOLUTION.md`).
- The HTTP routes that record a governance position or set a switch
  (`POST /governance/pipelines/:id/position`, `POST /operator/switches/:name`, and the other
  governance writes that used to need the engineer's bearer token) accept the operator's token as
  well and record which principal acted. The engineer's token can never cast the operator's
  position.

## 4. Mandates and privileges

### 4.1 Mandates

A mandate (`lib/crane/mandate.ex`) has a holder, an action, an instance pattern, an expiry, a
cycle (`job`, `pipeline`, `action`, `window`) and a source. The default lifetime is 24 hours; the
maximum is 30 days. The registry (`lib/crane/mandate/registry.ex`) closes a mandate when it
expires. State: **ON**.

### 4.2 Privileges

A privilege (`lib/crane/mandate/privilege.ex`) is a standing grant with a holder, an action, the
channels it applies on, and flags. `audit: true` means every use is recorded and reaches the
audit committee's docket. A privilege has no expiry; it ends by revocation. Sources are `seed`
(shipped with the system), `authority`, or `pipeline` (decided by a vote). State: **ON**.

Granting a privilege by vote (`lib/crane/mandate/privilege_grant.ex`) takes a `strong` vote and
then a ratification by a ratifier, which defaults to the operator.

### 4.3 Standing review

`Crane.Mandate.StandingReview` (`lib/crane/mandate/standing_review.ex`) reviews privileges weekly:
purpose, bursts of use, repeats, and dormancy (30 days without use). A verdict to remove a
privilege is itself a vote (`lib/crane/mandate/standing_derogation.ex`). State: **record-only**.
Its default mode `observe` records `standing_review_would_derogate` and changes nothing.

## 5. Mandate strength tiers

Every action that needs a mandate has a **strength**: how strong the vote must be
(`lib/crane/mandate/strength.ex`). The tiers:

| Tier | Requirement |
|---|---|
| `economic` | No vote. Granted while the vendor call budget is armed. |
| `workgroup` | 2 peer sign-offs. |
| `peer` | 5 approvals. |
| `majority` | More than half of a turnout of at least half the electorate, and at least 5 supporters. |
| `qualified` | Two thirds of a turnout of at least half, and at least 5 supporters. |
| `strong` | Two thirds of a turnout of at least two thirds, and at least 6 supporters. |
| `unanimous` | No dissent, from a turnout of at least half, and at least 7 supporters. |

The strength of an action comes from its reach class. Most classes need `peer`. `shell`,
`process_exec`, `code_exec` and a few others need `qualified`. `filesystem_write`,
`soul_mutation`, `skill_mutation`, `governance`, `actor_spawn` and `credential` need `strong`.
Named governance actions have their own tiers: for example `script_publish` is `workgroup`,
`pipeline:override` is `strong`, `global_soul:amend` is `majority`. A petition opened with a
`depth` greater than zero is raised one tier for every two levels of depth, up to `strong`
(`Strength.escalate/2`). The depth is the delegation depth of the job that asks
(`lib/crane/tools/request_mandate.ex`), so a petition raised from deep inside a delegation chain
needs a stronger vote than the same petition raised at the top.

## 6. Petitions and the electorate

An actor that needs a mandate opens a petition (`Crane.Mandate.Petition.open/4`,
`lib/crane/mandate/petition.ex`). State: **ON**.

- If the action's tier is `economic`, the mandate is granted without a vote
  (`lib/crane/mandate/economic.ex`).
- Otherwise a vote opens. The **electorate** is the members of the petitioner's plane, minus the
  petitioner. A stakeholder roster is used instead when the action has one and it is large
  enough.
- If the roster has fewer than 7 members (`:mandate_petition_min_roster`), the petition is seated
  on a single **arbiter** instead. The arbiter is configured by `:mandate_petition_arbiter`. Its
  default is the responsible principal (`Crane.Principals.responsible/0`): the engineer when the
  engineer channel is enabled, otherwise the operator; and the operator when the responsible
  principal is the petitioner. The same default applies to privilege grants, graph patches, plan
  decompositions, tutor transfers, the soul-patch legacy seat, plane secession, gap notices, audit
  follow-ups and cost and vendor alerts: where a default used to name the engineer, it now names
  the responsible principal. With no engineer configured they all go to the operator. When the
  arbiter is the operator, the small-roster escalation that would widen the electorate is skipped.
- A petition that nobody decides is withdrawn after 7 days. A petition seated on the operator does
  not lapse.
- The petitioner never chooses its voters.
- A job that the system started itself (it has no principal channel) cannot petition the operator
  for a permission. With no engineer configured, such a petition is refused at once.

## 7. The pipeline

A pipeline (`lib/crane/governance/pipeline.ex`, server `lib/crane/governance/pipeline_server.ex`)
records one decision. State: **ON**.

1. **Propose.** `pipeline_proposed` is appended.
2. **Positions.** Each voter records `assent`, `dissent` or `abstain`, with a defence
   (`position_recorded`). A voter may mark a dissent as a **hold**; an active hold stops a quorum
   pipeline from passing (`hold_veto`, on by default). A second round can be opened for members
   who abstained.
3. **Tally.** The pipeline resolves to `passed`, `rejected`, `withdrawn`, `lapsed` or `held`
   against its strength tier (`pipeline_resolved`).
4. **Enact.** Only a `passed` pipeline can be enacted (`pipeline_enacted`).

At most 50 pipelines may be open at once.

**Override.** `Crane.Governance.Pipeline.override/5` forces an outcome. It records the authority
class, marks the pipeline `audit_required`, and requires a warrant (`:override_warrant_mode`,
default `enforce`). An override is a `strong` governance action.

### 7.1 Waking voters

Actors are not processes that wait for work. When a pipeline opens,
`Crane.Governance.Wake` (`lib/crane/governance/wake.ex`) starts a job for each roster member on
the `wake` channel, up to 5 per pipeline. That job can do little besides read the pipeline and
cast its own position. Switch: `CRANE_WAKE_MODE` (`enact`, `observe`, `off`). State: **ON**
(`enact`).

## 8. The operator's standing and console

The operator is outside the system's actors. The operator's authority is recorded, not
expressed as a vote weight:

- In a roster vote, the operator has no seat and no weight.
- When a petition is seated on the operator as arbiter, the operator's decision is recorded as an
  ordinary position on that pipeline (`Crane.Mandate.OperatorSignoff.decide/4`,
  `lib/crane/mandate/operator_signoff.ex`). The arbiter regime has a quorum of one, so that
  position decides.
- The operator and the engineer are among the default **authorities**
  (`Crane.Mandate.authorities/0`). An authority acting without a mandate is admitted through an
  audited bypass that is recorded; a revoked privilege disables that bypass for the action.
- An override cast by the operator or the engineer is recorded as external. The audit committee
  cannot restore or override a pipeline in which the operator or the engineer cast a position.

### 8.1 The console

The operator reaches all of this over HTTP, as the channel `operator` (section 3), with the
operator's bearer token. The node verifies that token itself against
`CRANE_OPERATOR_ALLOWED_TOKEN_SHA256`, the SHA-256 of the token (a plaintext variant,
`CRANE_OPERATOR_ALLOWED_TOKENS`, also exists). The installer sets the hash form. The engineer's
token, and no token, are refused with 401 on every operator route. A token configured for both
principals is refused everywhere. The routes (`lib/crane/router.ex`,
`lib/crane/operator/console.ex`, `lib/crane/channels/operator_endpoint.ex`):

| Route | What it does | CLI |
|---|---|---|
| `POST /operator/tasks` `{"goal", "max_steps"}` | Starts a job with the operator's standing; `201 {ok, job_id, blackboard_id}`. | `./crane ask` |
| `POST /channel/operator/message` `{"text", "conversation_id"?}` | One turn of the operator's conversation, through intake as the operator. Replies also land in the outbox. No attachments; over 20,000 characters is refused with 413. | `./crane chat` |
| `GET /operator/pending` | What waits on the operator (below). | `./crane inbox [--json] [--ack]` |
| `POST /operator/decisions` `{"ref", "stance", "reason"}` | Casts the operator's position, `assent` or `dissent`. The reason is cut at 2,000 characters. A second decision on the same ref answers 404. | `./crane decide <ref> assent\|dissent --reason "..."` |
| `GET /channel/operator/outbox`, `POST /channel/operator/outbox/ack` `{"id"} \| {"all": true}` | Read and acknowledge the operator's messages. | `./crane inbox --ack` |

`./crane status` reads the node's health, budget and evolution summary.

**What the operator is told.** When work cannot go on until a person decides, or a person should
look at something, the system writes one event to the `attention` stream and one message to the
outbox of the responsible principal (`lib/crane/attention.ex`, `lib/crane/principals.ex`; see
`docs/ARCHITECTURE.md`, section 2.8). `GET /operator/pending` returns, in separate lists: open
sign-offs and petitions seated on the operator (each with its reason and tier), pipelines whose
arbiter is the operator, board items addressed to the operator (and to the engineer while no
engineer is configured), and unacknowledged outbox messages. Each list is cut at 200 entries,
and `counts.truncated` says so. Each principal's outbox keeps at most 500 messages: acknowledged
ones are dropped oldest first and unacknowledged ones are never dropped. A message's text is cut
at 8,000 characters.

**How the operator decides.** `./crane inbox` shows a ref for each sign-off or pipeline.
`./crane decide <ref> assent|dissent --reason "..."` casts the operator's position on it. For a
mandate petition the console goes through `OperatorSignoff.decide/4`; for another open pipeline
whose recorded arbiter is the operator it records the position directly. The ref must be the
petition's id, not its name. The engineer can never cast the operator's position. The decision is
an ordinary recorded position, so the audit committee sees it like any other. A job that was
parked on the petition resumes when the petition passes.

**Verified once on a running stack with a real model.** A request that needed a locked tool opened
a petition; the petition appeared in `./crane inbox` with its reason and tier;
`./crane decide ... assent` passed it; the parked job resumed, ran the command once under that
mandate, and answered.

**Limits.** A privilege grant that awaits the operator's ratification has no HTTP route yet. The
console takes no attachments. Board items created for operator tasks stay `pending` on the board
after the job is done. A job the system started itself cannot petition the operator (section 6).

## 9. The audit committee

The audit committee (`lib/crane/auditor/`) is the designed check on the system's own actors,
including self-evolution. State: **ON**.

- **Charter.** `priv/auditor/charter.md` is given to every seat. It sets the committee's
  jurisdiction (the system's actors; not the operator or the engineer), how to reason from
  evidence, and the limit of its powers.
- **Seats.** Three by default (`:auditor_committee_size`; the size must be odd and at least 3;
  `lib/crane/auditor/seats.ex`). Seats are filled from the models of the `audit` role. When fewer
  distinct models are available than seats, the strongest model is repeated, and the session
  records the committee's diversity as degraded. Nothing blocks an audit with degraded diversity.
- **Schedule.** A docket review once a day and a functioning review once a week
  (`lib/crane/auditor/scheduler.ex`). An emergency-class docket item triggers an immediate review
  (`lib/crane/auditor/docket.ex`). `CRANE_AUDITOR_SCHEDULE` (`on`, `off`; default `on`) turns off only
  these self-scheduled reviews: an audit called by the operator and an emergency audit still open.
- **Docket.** Acts that carry an audit obligation become docket items: uses of audited
  privileges, emergency acts (cascade intervention, global soul amendment, privilege derogation,
  code ratification by the ladder), votes that settled below their quorum, and every enacted
  self-change.

### 9.1 Levers

The levers are a closed set (`lib/crane/auditor/powers.ex`):

| Lever | Who may use it |
|---|---|
| `freeze`, `unfreeze`, `release_freeze` | Any single seat (unilateral). |
| `kill_job`, `revoke_privilege`, `release_cascade_hold`, `hold_correlations`, `withdraw_petition`, `set_guard_mode`, `clear_audit_gate`, `extend_audit_gate`, `restore_pipeline`, `override_pipeline` | The committee: a correction is enacted only when a majority of seats proposes the same lever on the same target (`lib/crane/auditor/committee.ex`). |

- **Freeze** (`lib/crane/auditor/freeze.ex`): new work matching the freeze is held and running
  jobs pause at their next step boundary. Nothing is killed. A freeze can be scoped (by channel,
  actor, plane, correlation root, initiative or job) and expires after a time limit (two hours by
  default). While a freeze is active, no self-change is enacted. If the freeze's table cannot be
  read, `Crane.Auditor.Freeze.active?/1` answers "not frozen" (fails open), while the
  self-evolution check `Crane.Evolution.enactable?/0` answers "frozen" (fails closed).
- **`set_guard_mode`** switches the kill, override, grant and cascade guards between `observe`
  and `enforce`, and can set self-evolution to record-only (`evolution` → `observe`).
- **`restore_pipeline`** undoes an in-system override. **`override_pipeline`** overrides a vote
  whose record shows it was not a real decision of its voters. Both need a written reason, and
  both are refused for a pipeline in which the operator or the engineer cast a position.

## 10. The cascade guard

`Crane.Governance.CascadeGuard` (`lib/crane/governance/cascade_guard.ex`) with
`Crane.CascadeLedger` (`lib/crane/cascade_ledger.ex`) watches the tree of jobs that grows from
one root. Thresholds: 3 spawns per root in a 15-minute window, 8 globally, 4 forks per root, 2
reanimations. When a tree is degenerate, the guard holds new spawns for the implicated roots and
proposes an escalation. The hold is released automatically after a bounded time (at most four
hours). Switch: `:cascade_guard_mode`. State: **ON** (`enforce`).

## 11. Guards that only record

These guards record what they would do and act on nothing. A tripped guard still opens an audit.

| Guard | File | Records | State |
|---|---|---|---|
| Kill guard | `lib/crane/kill_guard.ex` | An actor killing jobs. | **record-only** (`:kill_guard_mode` = `observe`) |
| Override guard | `lib/crane/governance/override_guard.ex` | Overrides of votes. | **record-only** (`:override_guard_mode` = `observe`) |
| Grant guard | `lib/crane/governance/grant_guard.ex` | Grants of privileges. | **record-only** (`:grant_guard_mode` = `observe`) |
| Audit gate | `lib/crane/audit_gate.ex` | A global hold on audit findings. | **record-only**; `enforce` is refused in this version. |
| Standing review | `lib/crane/mandate/standing_review.ex` | Privileges that should be removed. | **record-only** |

The committee's `set_guard_mode` lever can turn the kill, override and grant guards to
`enforce`. In `enforce` mode they propose an escalation to a person.

## 12. States in this version

| Mechanism | State |
|---|---|
| Reach classes, the gate, channel policy | ON |
| Mandates, privileges, petitions, strength tiers | ON |
| Pipeline, positions, tally, enactment, hold veto | ON |
| Waking voters | ON |
| Override with warrant | ON |
| Audit committee, docket, scheduled reviews, freeze, majority-gated levers | ON |
| Cascade guard | ON (enforce) |
| Kill, override and grant guards | record-only |
| Standing review of privileges | record-only |
| Groups (form, join, leave, group votes; `lib/crane/groups.ex`) | shipped-but-off (`groups_enabled: false`) |
| Spawning new actors (`spawn_actor` tool, spawn proposals) | shipped-but-off (`docs/COMPONENTS.md`) |
| The operator's console: `operator` channel, pending list, decisions, outbox | ON |

## 13. What this design does not give you

- **No group-governance modes.** There is no choice between governance styles for a group of
  actors (for example, delegation to a leader versus direct votes). Groups ship switched off.
- **No sortition.** Electorates are derived from plane membership and stakeholder rosters, not
  drawn by lot. (Workshops may fill seats by a random draw from judging seats; that is not an
  electorate for a binding vote.)
- **No stop-everything switch.** The freeze holds matching new work and pauses running jobs, and
  it expires. There is no single act that stops every process and stays stopped. To stop the
  system, stop its containers.
- **One node.** Governance state lives in one BEAM node and one Postgres database. There is no
  replication and no consensus between nodes.
- **The seats may all be one model.** If one model is configured, every audit seat and every
  voting actor is the same model with different instructions. Votes and audits then measure the
  consistency of one model, not independent judgement. The audit report records degraded
  diversity; nothing else compensates.
- **Votes are model output.** A position is a model's answer to a prompt that includes the
  record. The record shows what was decided and why it was argued; it does not prove that the
  reasoning was sound.
