# Components: what you are installing

crane was derived from a private prototype that ran for one person on one machine. This
document lists what this version ships and in which state, and why. Numbers marked "in the
prototype's record" come from that prototype's event record; they describe how the mechanism
behaved there, not how it will behave on your install.

## The three states

- **ON**: runs by default in an install made with the setup wizard's default preset (`guided`).
- **SHIPPED, OFF**: the code is in the tree and has a switch, but does nothing, or only records
  what it would do, until you turn it on.
- **NOT INCLUDED**: not in the tree.

## The rule used for every row

1. **Evidence.** A mechanism is ON only if it acted on real work repeatedly in the prototype's
   record, or was driven end to end by a real model in a recorded trial, and its failure mode on
   someone else's machine is bounded (spend-capped, reversible, no outward effect).
2. **Spend.** Anything that calls a model in the background is bounded by the budget (hard caps by
   default) and by its own pacing caps. How much of it runs is your choice (`autonomy.preset` in
   `crane.yaml`), not a hidden default.
3. **Portability.** Anything that existed because of the prototype's machine, model vendor,
   persona or domain-specific work is not included.
4. **Observers.** A mechanism that only records what it would do stays in record-only mode when it
   is cheap (no model call) and something in the tree reads the record. Otherwise it is off.

## ON by default

| Component | State | Evidence and reason |
|---|---|---|
| Event-sourced core: event store, durable log, job queue, context buffer, prompt builder | ON | The substrate of every job in the prototype (hundreds of thousands of events in its record). |
| Reasoning loop (ReAct over a JSON text protocol; no native tool calling needed) with its report and evidence checks (verification gate, report check, sourced numbers, done status) | ON | About a thousand jobs a month in the prototype's record; the self-verification checks fired thousands of times. A self-changing system without them is unsafe. |
| Tool contract, tool runner, about 75 tools (files, shell, scripts, delegation, board, governance, notebooks, introspection, data stores) | ON | Proven by use. Each tool declares what it may reach; the gate decides. |
| Mandate gate (fail-closed permissions), channel policy (deny by omission), reach classes, petitions | ON | Thousands of gate decisions a month in the prototype's record. The core safety property. |
| Governance pipeline: propose → electorate → positions → tally → enact; waking an idle actor to vote | ON | Actors cast reasoned votes in the prototype (140 in a month, for and against). Waking is what makes a vote happen. |
| Cascade guard (holds a runaway job tree) | ON (enforce) | Enforcing in the prototype; six real interventions in its record. Bounded in time. |
| Cost ledger with hard caps (`budget.mode: enforce`), burn-rate line, call-count breaker; a second, independent cap at the gateway | ON | A new install's key gets hard caps until its operator chooses otherwise; caps that only alert are available as a choice (`budget.mode: alert`). |
| Delegation with concurrent fan-out | ON | 551 delegations in a month in the prototype's record. |
| Capability lookup (contacts learned from use → neighbourhood → index → honest "nothing") | ON | 2,700 bonds formed in a month in the prototype's record; an honest miss is recorded as a gap. |
| Memory carriers: notebooks, conversation memory, context capsules, local embeddings | ON | Live and busy in the prototype. |
| Lessons after each job (`memory.lessons`) | ON, a stated choice | Extraction and recall work. The prototype's measurements did NOT show that lesson text in the prompt changes behaviour. Costs about one model call per job. Kept on because the record it builds is what the self-review cards and future consolidation read; the setup wizard states the cost and offers to turn it off. `CRANE_MEMORY_LESSONS=off` stops extraction and retrieval and costs no model calls; lessons already stored stay. |
| Self-evolution, doors `script`, `role`, `close` (preset `guided`) | ON | Each was driven end to end by a real model in the prototype's trial on a copy of its live state: a builder wrote, tested and proposed a script, peers voted, the runtime published it; actors wrote themselves role notes from their own record; the closer closed stale needs with evidence. An adversarial review broke three guarantees before that trial, and all were fixed with replay tests. Low blast radius: a script runs fenced with no network; a role note is the actor's own. See `docs/SELF-EVOLUTION.md`. |
| Needs pipeline feeding it: gap detection → need → gradient of who is asked → activation; workshops (three actors plus an adversarial seat); daily planning session | ON (preset `guided`) | Same trial. Pacing: at most 2 activations an hour, 8 a day, 2 workshops a day. |
| Curiosity loop (the system investigating its own failures with read-only tools; `CRANE_CURIOSITY_MODE`: `active`, `observe`, `off`) | ON (preset `guided`), bounded to two windows a day | 91 cycles in a month in the prototype's record. |
| Audit committee (three seats; daily docket review; levers: freeze, kill a job, revoke, override, and others, majority-gated) | ON | The one governance body with a record of real corrective acts in the prototype. `CRANE_AUDITOR_SCHEDULE=off` stops only the reviews it schedules for itself; an audit called by the operator or opened by an emergency-class docket item still runs. It is the designed check on self-evolution: every self-change lands on its docket, and it can turn evolution to record-only. With one configured model the three seats are the same model: diversity is degraded, and every report says so. |
| Troubleshooting command (`./crane rescue check`, `dump`, `ask`) | ON | Read-only; works with the node down. |
| Code sandbox (`code_act`: model-written Python in a kernel fence, no network), for the builder actor only | ON when the kernel can fence; refused otherwise | The `script` door needs it. Fail-closed: no fence, no run. `CRANE_SANDBOX_REQUIRE_FENCE=false` (`sandbox.require_fence: false`) lets `code_act` run without the fence and marks every result `fenced: false`; published scripts always need the fence. `GET /health` reports the state (`fenced`, `unfenced`, `unavailable`). See `docs/SECURITY-MODEL.md`. |
| HTTP API behind the gateway (bearer token at the door), operator command line | ON | New in this version. |
| Operator console: the `operator` channel, `./crane ask`, `chat`, `inbox`, `decide`, `status`; an outbox of messages for the operator | ON | New in this version. Driven end to end on a running stack with a real model: a request that needed a locked tool opened a petition, the petition appeared in `./crane inbox`, `./crane decide ... assent` passed it, the parked job resumed and answered. See `docs/GOVERNANCE.md`, section 8. |
| Egress perimeter: the application container has no route out; the gateway holds the keys, allows only configured provider hosts and requires an internal token that only the node holds on its provider routes | ON | New mechanism in this version: allowlist-only egress, with the keys held outside the application. Checked on a test stack: a connection from the application container to a public address fails and names do not resolve. |

## SHIPPED, OFF (switch it on when you trust it)

| Component | State | Why off | Switch |
|---|---|---|---|
| Self-evolution doors `soul`, `form`, `experiment` | record-only in `guided`; ON in preset `full` | Their tests pass; none was driven by a real model in the trial. | `CRANE_EVOLUTION_DOORS_OBSERVE` |
| Self-evolution door `code` (the system proposing changes to its own source) | record-only in every preset | Every rung of the code ladder ends at a human merge and rebuild; the image has no build toolchain in this version. | none |
| Orchestrator watch (a periodic seat that reads the system's state) | off; `observe` in `full` | Its trial in the prototype was unfinished (data not yet read), no lever is wired to it, and it costs model calls. | `CRANE_ORCHESTRATOR_WATCH_MODE` |
| Kill guard, override guard, grant guard (escalate when an actor kills, overrides or grants) | record-only | Record-only in the prototype too; no enforcement history. | config keys (`:kill_guard_mode`, `:override_guard_mode`, `:grant_guard_mode`) |
| Plan engine: decompose a goal into a graph of sub-goals | record-only (experimental) | Ten activations in the prototype's lifetime, all probes; nothing inside proposes a plan. | `CRANE_DECOMPOSE_MODE`, `CRANE_DISCOVER_MODE` |
| Spawning new actors (proposal, admission vote, builder) | off | Four spawns in the prototype's lifetime, all pushed from outside. The `spawn_actor` tool exists and is mandate-gated; the path that would make a spawned actor routable is off. | config keys |
| Groups (form, join, leave, group votes) | off | Zero uses in the prototype. Workshops, which are ON, do not need it. | `groups_enabled` |
| "Asked before" note for voters; "how this went before" note; request history; routine profiling and tiering | record-only or off | Measured in the prototype: the notes did not change behaviour. | `CRANE_ASKED_BEFORE_MODE`, `CRANE_REQUEST_HISTORY_MODE`, and others |
| Resource-economy experiments (liquidity pool, retroactive funding), credibility replay, strategy and assignment observers | record-only | Never acted in the prototype. | config keys |
| Soul-patch proposals drafted from lessons (reflexion bridge) | record-only | Its automatic proposer never opened a pipeline in the prototype. | config key |
| Phase forks (speculative job phases) | off | Experimental in the prototype. | `PHASE_*` |
| MCP server (exposes crane's tools to MCP clients) | off | Opt-in; bearer-gated. | `channels.mcp` |
| Engineer channel (a second principal: an external engineering agent or person with its own token) | off | Optional by design. | `channels.engineer` |
| Chat-bot channel | off, experimental | Not exercised by this version's install test; needs an egress exception for the bot service. | `channels.telegram` |
| A native path for one local model server (grammar-constrained decoding, slot save and restore) | off | Local servers are reached over the OpenAI-compatible wire like any provider. | `CRANE_ROUTING_MODE` |
| Alert-only budget (`budget.mode: alert`) | available | A personal choice. | `budget.mode` |

## NOT INCLUDED in this version

| Component | Why |
|---|---|
| Domain subsystems of the prototype for generating and processing media, with their tools, calibration data and documents | Tied to one deployment's services; not portable to a stock install. |
| Device scheduling (leases, duty breakers, a model scheduler) | Existed to share one device between several services. |
| A chat-persona plane | Flavour, not function. Two pieces of plumbing that lived there were kept under neutral names: the question router behind `ask`, and telling a person about a blocked item. |
| The prototype's vendor routing profile, its model registry rows, prices and benchmarks | Models are chosen by role from your own providers. |
| The prototype's host-level deployment scripts | Replaced by the compose topology and the gateway. |
| The prototype's test suite (about 13,000 tests) | Much of it replays private operational records. It was run against this port as a regression check and is not published. A smaller set written or vetted for publication ships. |
| A web or fetch tool, an MCP client, a "bring your project" door, three group-governance modes, sortition, a full-stop protocol, one process per actor | Never built in the prototype either. See `docs/GOVERNANCE.md`, section 13. |

## What a node does with no configuration

The table above describes an install made with `./crane setup`. A node started without the
installer's environment is more conservative, not less. Every mode-style switch is listed with its
default, the value in force and what it gates in one inventory: `GET /switches` on a running node
and, for the defaults, `docs/SWITCHES.md` (generated from `lib/crane/switches.ex` by
`mix crane.switches.doc`; a test keeps the two equal). With no configuration:

- Self-evolution (`CRANE_EVOLUTION_MODE`), need activation, triage animation, gap notices, audit
  follow-ups, spawn triage and denial recurrence only record what they would do.
- The curiosity loop observes (`CRANE_CURIOSITY_MODE=observe`). The code judge
  (`CRANE_CODE_JUDGE_MODE`), the orchestrator watch (`CRANE_ORCHESTRATOR_WATCH_MODE`) and the
  request-history note are off.
- The cost ledger enforces its hard caps (`CRANE_COST_LEDGER_MODE=enforce`).
- Trusted origins are the loopback range only (`CRANE_TRUSTED_ORIGIN_CIDRS`).
- Lessons are on (`CRANE_MEMORY_LESSONS=on`), the audit committee's own schedule is on
  (`CRANE_AUDITOR_SCHEDULE=on`), and the code sandbox refuses to run without the kernel fence
  (`CRANE_SANDBOX_REQUIRE_FENCE=true`).
- No provider is configured unless `CRANE_CONFIG_JSON` names a configuration file or a single
  endpoint is given by environment (`docs/CONFIGURATION.md`). There is no default database
  credential: without `DATABASE_URL` the node runs with no store. No crash dump is written
  (`ERL_CRASH_DUMP_BYTES=0`), because a dump can contain tokens.

The installer's autonomy preset turns the mechanisms in the first table on explicitly, one switch
at a time. All state lives under `CRANE_DATA_ROOT` (default `/data`); see `docs/ARCHITECTURE.md`,
section 4, for the paths.

## Known gaps between this table and the code

- The `spawn` door name is accepted by `CRANE_EVOLUTION_DOORS_OBSERVE` but has no implementation.
