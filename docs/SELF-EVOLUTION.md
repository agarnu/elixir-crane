# Self-evolution

crane can change parts of itself: publish a script, write an actor's role notes, close a need,
amend a section of an actor's document, embed a routine form, run an experiment, propose a source
change. This document describes the loop that does it, the safety properties built into the loop,
its pacing caps, what is on by default, and the evidence for it and its limits.

Governance terms (petition, pipeline, mandate, privilege) are
defined in `docs/GOVERNANCE.md`.

## 1. The loop in one paragraph

A **need** is written down. A **gradient** decides who is asked to answer it, from the actor it is
addressed to up to a workshop. The answer is a **typed change** handed to the one **door** for
that kind of change. The door opens the decision that this kind of change already needed without
self-evolution (a peer vote, an arbiter, a human merge, or none). The runtime enacts only what the
decision passed, then checks the artefact it wrote. The change is a row in the **change ledger**
and owes a **readback**. A verified change credits the actors who produced it, which changes who
is asked first next time.

```
need ──► gradient: who is asked ──► typed change ──► its door ──► decision
  ▲                                                                   │
  │                                                        runtime enacts what passed,
  │                                                        checks the artefact
  └──── credit moves who is asked next ◄──── ledger row, readback ◄───┘
```

## 2. Needs

A need is a **trace** (`lib/crane/trace.ex`, stream `governance:traces`). Writing one costs no
model call.

- **Kinds**: `standing_request`, `gap` (with subkinds such as `gap:tool`, `gap:skill`,
  `gap:actor`, `gap:need`, `gap:code`), `question`, `item`, `staffing`, `systemic_failure`,
  `routine`, `improvement`, `self_review`.
- **Fields** include the text (clipped), the plane, explicit candidates, who wrote and who detected
  it, recurrences, attempts, status, resolution, claim holder, and **origin**.
- **Statuses**: `open`, `claimed`, `unmet`, `closed`. Writing an existing key records a recurrence
  instead of a duplicate.
- **Writers**: gap notices (`lib/crane/needs/gap_notice.ex`), the capability-gap policy
  (`lib/crane/needs/spawn_policy.ex`), the audit follow-up
  (`lib/crane/improvement/audit_followup.ex`), self-review (`lib/crane/evolution/self_review.ex`),
  the daily session (`lib/crane/evolution/session.ex`), routine detection
  (`lib/crane/improvement/routine_shapes.ex`), the system sweep, the clarification router, the
  board, and actors through the `report_gap` tool.

## 3. The gradient: who is asked

`Crane.Trace.Router` (`lib/crane/trace/router.ex`) and `Crane.Trace.Activation`
(`lib/crane/trace/activation.ex`) evaluate open needs. Each tier has a threshold; a need's
stimulus grows with recurrences, age and failed attempts, so an unanswered need climbs. The tiers,
cheapest first (`@tiers` in `lib/crane/trace.ex`):

| Tier | Who is asked |
|---|---|
| `addressed` | The actors the need names, or the actor a self-review or routine need is about. |
| `interest` | Actors whose soul declares an interest in this kind of need. |
| `learned` | Prior closers: actors whose threshold for this kind was lowered by earlier verified closes. |
| `neighbourhood` | The detecting actor's neighbours that a capability search also returns. |
| `discovery` | A confident hit of the capability search (`lib/crane/discovery.ex`), and the owners of the capability. |
| `closer` | The plane's closer (`board-closer`). It first acts alone: close with evidence, pass the need on, or convene a workshop. |
| `orchestrator` | No actor: a staffing response (a `staffing` need, a notice, a docket note). |

Among the candidates whose threshold the need's stimulus exceeds, those with the lowest threshold
are kept, and one is drawn with weight proportional to its count of verified closes plus one. An
answer is a bounded job (an **activation**) under the chosen actor's identity on the channel
`activation` (or `activation_ext` for needs of external origin).

A **workshop** (`lib/crane/workshop.ex`, `lib/crane/workshop/`) is convened by the closer, or by an
actor that holds the need, when one actor is not enough. It invites up to 4 actors (interest
holders, prior closers, neighbours, actors that already tried) and fills to at least 3 agentic
members. One adversarial seat (the `doubt` actor) joins the review. Rounds:

1. `proposing`: each member writes a typed proposal or declines, without seeing the others.
2. `reviewing`: each member and the adversarial seat reviews the others' proposals as sound or
   flawed. Nobody reviews their own.
3. `converging`: the convener finalises one product.
4. The product goes to its door, carrying the hash that the members reviewed.

A workshop uses at most 12 jobs, with a time limit per round. At most 2 workshops run at once.

## 4. Doors

An actor proposes a change with the `evolve` tool (`lib/crane/tools/evolve.ex`). The change goes to
`Crane.Evolution.Ledger.propose/2` (`lib/crane/evolution/ledger.ex`), which hands it to its door
(`lib/crane/evolution/door.ex`, `lib/crane/evolution/doors/`). Each door implements `validate`,
`open`, `status`, `enact`, `verify`, `readback` and `revert`.

| Door | The change | The decision it opens | What the runtime checks |
|---|---|---|---|
| `script` | A script: name, runtime, source, description, capabilities. | A `script_publish` petition at `workgroup` strength: two peer sign-offs from the roster the petition derives. | The published bytes hash to the reviewed hash. Readback: uses of the script over 14 days. |
| `role` | The proposing actor's own role document. | None: an actor's role notes are its own to write. | The written body hashes to the proposed body. |
| `close` | A resolution (`moot`, `duplicate`, `already_met`, `not_actionable`) with at least 20 characters of evidence. | None beyond its rule: only the plane's closer, or a workshop whose adversarial seat signed the exact close. | A need closed as a duplicate points to a need that is still open. Nobody is credited. |
| `soul` | One section of the proposing actor's own soul. | The soul review pipeline with its arbiter seat (`lib/crane/governance/soul_patch.ex`). | The section in the live soul matches the proposal. |
| `form` | A routine key with prefetch rules. | A `routine_form:embed` petition at `workgroup` strength. | The routine's current form is the embedded one. Readback: fallbacks over 14 days. |
| `experiment` | A pre-registered comparison, or joining one. | A record decision. A pooled experiment waits for each member's consent and lapses after 7 days. | The experiment is open. It starts at enactment, never at proposal. |
| `code` | A tracked need for a source change. | A `code-author` job drafts a code proposal (`lib/crane/governance/code_proposal.ex`); gates, a judge and the code ladder (`lib/crane/code/ladder.ex`) follow. | The exported proposal file hashes to the record. |

Rules that hold at every door:

- A door enacts only on its decision's recorded outcome, never on the proposer's word.
- The ledger refuses a change that does not validate, a duplicate, and a change from an actor that
  may not propose (agency level below 1, inactive, or a channel actor).
- **The code door ends at a person.** Every rung of the code ladder is `mentored` by default: a
  person ratifies. A ratified proposal is exported as a file under the code-proposal directory,
  and a person applies it (merge and rebuild). This version contains no mechanism that loads
  changed code into the running node.
- `spawn` is a reserved door name with no implementation in this version. New actors are not
  created through self-evolution.

## 5. The change ledger and the readback

Each change is a `Crane.Evolution.Change` (`lib/crane/evolution/change.ex`) on the stream
`evolution:changes`, held in ETS and rebuilt by replay. A row records the door, origin, proposer,
job, channel, need, workshop or session, the artefact and its hash, the decision, the signers, the
status history, the effect and the readback.

Statuses: `observed` (record-only), `proposed`, `deciding`, `passed`, `enacted`, `verified`,
`read_back`, `rejected`, `lapsed`, `failed`, `reverted`. A decision that is not reached in 7 days
lapses.

After verification, a door may attach a **readback**: a query that counts events before and after
enactment, due after a window (14 days for the `script` and `form` doors). The ledger's periodic
tick runs readbacks that are due. The `role`, `soul`, `code` and `experiment` doors attach no
readback in this version.

After a verified change, the ledger closes the need (on the conditions in section 7), credits the
actors, notifies the workshop if there was one, and writes a docket note for the audit committee.

## 6. How the outcome moves who is asked next

A verified close credits its authors (`Crane.Trace.close_verified/3`). Credit lowers the credited
actor's threshold for that kind of need and adds to its record of closes; the `learned` tier and
the weighted draw read both. An activation that ends with no effect, or a failed job, raises the
actor's threshold for that kind. An activation cut by a restart (`interrupted`) returns the need
to open without a penalty.

Readback results are reported (by the session report and the ledger's status) but do not feed
back into thresholds or credit in this version.

## 7. Three entry scales

| Scale | Who writes the need | Who answers | File |
|---|---|---|---|
| **Per actor** | The runtime, from one actor's own record over 14 days (repeated failures, rejected reports, jobs at the step cap, activations with no effect). Over a threshold, a `self_review` need is opened, addressed to that actor, with an evidence card. At most 2 actors per tick; a 7-day cool-down. | That actor, alone, through its own doors (usually `role`). | `lib/crane/evolution/self_review.ex` |
| **Per graph** | Any seam: gaps, questions, failures, board items, audit follow-up. | The gradient (section 3), up to a workshop. | `lib/crane/trace/`, `lib/crane/workshop.ex` |
| **Daily planning session** | Once a day, the session surveys open needs, stuck items, recurring failure families, readbacks owed and spend headroom without a model call; one bounded planning job by the `steward` actor picks at most 3 items. The plan can only raise a need's stimulus or open a need; it never assigns work. Then it follows, runs due readbacks and writes a report. | Whoever the gradient chooses. | `lib/crane/evolution/session.ex` |

A session cut by a node restart is recorded as `session_stopped` and named in the next session's
report. It is not resumed. Workshops, by contrast, are resumed after a restart
(`lib/crane/workshop/supervisor.ex`).

The **curiosity loop** (`lib/crane/improvement/curiosity_loop.ex`) is a related but separate
mechanism: in two windows a day it investigates the system's own failures with read-only tools on
the `curiosity_loop` channel.

## 8. Safety properties built into the loop

| Property | How it is enforced | File |
|---|---|---|
| **What was reviewed is what is proposed.** | A workshop product must carry the hash its members reviewed; the ledger re-validates the product and refuses it if it hashes differently (`changed_since_review`). A script is re-checked against the voted draft before publication. | `lib/crane/evolution/ledger.ex`, `lib/crane/evolution/doors/script.ex` |
| **An actor's own word does not close a shared need.** | A change may name a need only if its proposer holds the claim. It closes that need only on a recorded decision, on a workshop whose adversarial seat (not the author) signed, or through the `close` door's rule. Otherwise the change stands and the need stays open with an `answered` mark for the closer to confirm. Only a need about the actor itself (its own self-review or routine) closes on its own change, without credit. | `close_basis` in `lib/crane/evolution/ledger.ex` |
| **Text keeps the origin it came from.** | A need records `origin`: `internal`, `operator` or `external`. Every writer passes on the least trusted origin of its sources. A need from an open channel (`tasks`, `http`, `mcp`, the chat-bot for non-operators, or an unknown channel) is `external`. | `lib/crane/trace.ex` |
| **Open-channel text cannot reach builder tools.** | An external-origin need is activated on `activation_ext`, which no frame grant names and which omits the `workshop` tool. The ledger refuses any change for an external-origin need. | `lib/crane/permissions/channel_policy.ex`, `lib/crane/trace/frame_grants.ex`, `lib/crane/evolution/ledger.ex` |
| **A builder's tools are honoured only for its own activation job.** | Builders (`code-runner`, `code-author`, `board-closer`, `investigator`) receive their working tools as audited **frame grants**. The gate honours a frame grant only in the holder's own top-level activation job, never in a delegated sub-job. | `lib/crane/trace/frame_grants.ex`, `lib/crane/mandate/privilege_registry.ex`, `lib/crane/mandate/privilege.ex` |
| **A freeze stops enactment.** | The ledger enacts and verifies only while `Crane.Evolution.enactable?/0` is true: mode `enact` and no auditor freeze. If the freeze table is missing, the check reads as frozen. | `lib/crane/evolution.ex` |
| **The audit committee can turn evolution to record-only.** | The committee's `set_guard_mode` lever (majority of seats) sets evolution to `observe`; every later change is recorded as `observed` and nothing is opened. | `lib/crane/auditor/powers.ex`, `lib/crane/evolution.ex` |

Every enacted change is also a docket item for the audit committee.

A freeze stops enactment. It also holds new activation and workshop jobs: every job passes the
freeze check when it is enqueued (`lib/crane/job_queue.ex`), and a job whose channel, actor, plane,
correlation root, initiative or job id matches the freeze's scope is held, not dropped. The
exceptions are the freeze's listed exemptions, jobs of the interactive channels (unless the freeze
includes them) and protected operator-edge jobs (`lib/crane/auditor/freeze.ex`).

## 9. Pacing caps

| Cap | Value | File |
|---|---|---|
| Activation launches | at most 2 an hour, at most 3 running | `lib/crane/trace.ex`, `lib/crane/trace/router.ex` |
| Daily activation allowance | 8 a day; verified closes earn more, up to 16; never below 2 | `lib/crane/evolution.ex`, `lib/crane/trace/allowance.ex` |
| Share for old needs | needs at the closer tier take at most half of the day's activations | `lib/crane/trace/allowance.ex` |
| Workshops | 2 a day; at most 2 running at once; at most 12 jobs per workshop | `lib/crane/evolution.ex`, `lib/crane/workshop.ex` |
| Open changes per actor | 3 | `lib/crane/evolution/ledger.ex` |
| Proposals per actor | 6 a day | `lib/crane/evolution/ledger.ex` |
| Code door | each author job takes one unit of the allowance | `lib/crane/evolution/doors/code.ex` |
| Daily session | at most 3 plan items | `lib/crane/evolution.ex` |
| Curiosity loop | two windows a day | `lib/crane/improvement/curiosity_loop.ex` |

All model calls these mechanisms make are also bounded by the cost ledger and the call-count
breaker (`docs/ARCHITECTURE.md`, section 10). In record-only mode the allowance records what it
would launch and launches nothing.

## 10. What is on by default

The installer's `autonomy.preset` in `crane.yaml` sets the switches. The default preset is
`guided`.

| Switch | `observe` | `guided` (default) | `full` |
|---|---|---|---|
| `CRANE_EVOLUTION_MODE` | `observe` | `enact` | `enact` |
| Doors held record-only (`CRANE_EVOLUTION_DOORS_OBSERVE`) | all (mode is `observe`) | `soul`, `form`, `experiment`, `code`, `spawn` | `code`, `spawn` |
| Needs wake actors (`CRANE_TRACE_ACTIVATION_KINDS`) | none | all kinds | all kinds |
| Search tiers may wake actors (`CRANE_TRACE_ENACT_SEARCH_TIERS`) | no | yes | yes |
| Gaps become needs (`CRANE_GAP_NOTICE_MODE`) | record-only | on | on |
| Audit recommendations become needs (`CRANE_AUDIT_FOLLOWUP_MODE`) | record-only | on | on |

So with the default preset, the `script`, `role` and `close` doors enact; `soul`, `form` and
`experiment` record only; `code` records only in every preset.

Why these three are on: each was driven end to end by a real model in the prototype's trial
(section 11), and each has a small blast radius. A script runs in the kernel-fenced sandbox with
no network (`docs/SECURITY-MODEL.md`); a role note is the actor's own document; a close changes
only the status of a need, with evidence, and credits nobody. The other doors pass their tests
but were not driven by a real model in that trial. The code door ends at a human merge, and the
image has no build toolchain in this version.

A node started without the installer changes nothing about itself. With no configuration
`CRANE_EVOLUTION_MODE` is `observe`, need activation wakes no actor, and triage animation, gap
notices, audit follow-ups, spawn triage and denial recurrence only record what they would do.
The curiosity loop observes, and the code judge is off. The full list of defaults is
`docs/SWITCHES.md`; a running node serves the values in force at `GET /switches`. The installer's
preset turns these on explicitly, one switch at a time.

## 11. Evidence and its limits

### 11.1 What was tested, and how

In the prototype, this loop ran for **one night's trial** on an isolated node that held a copy of
the prototype's live state (its event store and data directory), with real models.

What ran end to end in that trial:

- The gradient chose and activated real actors on real needs: a builder, the closer, and two
  actors doing self-review.
- A builder received its own tools for its own activation, wrote and tested a script, and
  proposed it. Two peers voted in their own jobs. The runtime published the script.
- A workshop of three actors plus the adversarial seat answered a real open question: three
  independent proposals, blind reviews, one product, closed through its door, in 8 jobs.
- The closer read job records, found the cause of a long-open failure need, and closed it with the
  evidence.
- Two actors turned their self-review cards into role notes through the `role` door.
- The daily session surveyed, planned and wrote its report.
- Governance interplay: under an auditor freeze a passed change was not enacted until release;
  the committee's lever turned evolution to record-only; a need from an open channel ran without
  builder tools and no change could be proposed for it; a builder's tools were refused to a
  delegated sub-job; the code ladder ratified nothing.

Before the trial, an independent adversarial review attacked eight guarantees of the first build.
It **broke three** (forgeable workshop sign-offs; any actor closing any need through a door that
needs no decision; paths by which open-channel text reached builders' tools) and weakened four
more. All findings were fixed before the trial, each with a test that replays the attack.

Running on real state then found **thirteen further defects** that every existing unit test had
passed. Twelve were fixed. The most serious: a builder could close a long-open need on its own
word. That is why an ordinary actor's close is now only an `answered` mark (section 8). The one
not fixed is listed below.

### 11.2 What is not proven

- **One night.** The loop has one night of real operation, on one system's state. There is no
  record of its behaviour over weeks.
- **Four doors were exercised by tests only**: `soul`, `form`, `experiment` and `code`. No real
  model drove them through in the trial.
- **Code changes end at a human merge.** The system cannot apply a source change to itself.
- **A session cut by a restart is recorded as stopped, not resumed.**
- **No readback has yet come due.** The first readbacks fall due 14 days after enactment; the
  trial was shorter. Whether readbacks measure what they intend is unknown.
- **No spawn door.** The system cannot create new actors through self-evolution.
- **No outward research.** The system has no web or fetch tool, and the application container has
  no route to the internet. Self-evolution can only use what is already inside the install.
- **The trial ran on the prototype**, before the port to this repository. This document does not
  claim that an equivalent trial was run on this version.
- **Models judge models.** Votes, reviews, the adversarial seat and the audit committee are model
  output. With one configured model they are all the same model.
