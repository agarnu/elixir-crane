# Architecture

This document describes crane as it is in this repository. It is written for two readers: a
developer who has never seen the system, and an AI coding agent that must understand the
repository from its files alone. Every mechanism is named with the file that implements it.

Related documents: `docs/GOVERNANCE.md` (permissions and decisions), `docs/SELF-EVOLUTION.md`
(how the system changes itself), `docs/SECURITY-MODEL.md` (boundaries and threats),
`docs/COMPONENTS.md` (what is on, shipped-but-off, or not included), `AGENTS.md` (rules for
changing the code). Switches are listed in `docs/SWITCHES.md`.

## 1. What crane is

crane is a self-hosted multi-agent framework written in Elixir. It runs as one BEAM node (one
operating-system process) inside a container, next to a Postgres database and a small gateway
container.

- Work arrives as a **job**. A job is one run of a reasoning loop: the node asks a language model
  for the next action, runs the tool the model chose, feeds the result back, and repeats until the
  model declares the job done.
- The node's participants are **actors**. An actor is a Markdown document (its **soul**) plus the
  jobs that run under its identity. A tool is also an actor (a **tool actor**).
- Every tool call passes a **permission gate** that fails closed. Permissions that a tool does not
  have by default are decided by recorded votes.
- Everything the node does is appended to an **event store** in Postgres. The event store is the
  record that governance, audits and self-evolution read.
- The system can change parts of itself (scripts, role notes, actor documents) through governed
  **doors**. See `docs/SELF-EVOLUTION.md`.

## 2. The request lifecycle

This section follows one request from arrival to reply.

### 2.1 Arrival on a channel

A **channel** is a named way into the node. Each channel has a policy (section 2.6 and
`docs/GOVERNANCE.md`). The HTTP router is `lib/crane/router.ex` (a `Plug.Router`, served by
Bandit). The entry points are:

| Entry point | Channel name | What it does |
|---|---|---|
| `POST /operator/tasks` | `operator` | Submits a goal with the operator's standing. Used by `./crane ask` (`tools/crane_cli/client.py`). Returns `201 {ok, job_id, blackboard_id}`. The node checks the operator's bearer token itself (`docs/SECURITY-MODEL.md`, section 4). |
| `POST /channel/operator/message` | `operator` | One turn of the operator's conversation (`lib/crane/channels/operator_endpoint.ex`). Body `{"text", "conversation_id"?}`; text over 20,000 characters is refused with 413; no attachments. Used by `./crane chat`. Replies are returned and also queued in the operator's outbox. |
| `GET /operator/pending`, `POST /operator/decisions`, `GET /channel/operator/outbox`, `POST /channel/operator/outbox/ack` | `operator` | What waits on the operator and how the operator decides (`lib/crane/operator/console.ex`, `lib/crane/channels/outbox.ex`). Used by `./crane inbox` and `./crane decide`. See `docs/GOVERNANCE.md`, section 8. |
| `POST /tasks` | `tasks` | Submits a goal as an external agent. The node checks the bearer token against `CRANE_TASKS_ALLOWED_TOKENS` (`lib/crane/sender_allowlist.ex`). The installer does not set that variable, so on an installed node this route answers 401 to every caller. |
| `POST /jobs` | `http` | Submits a job of a given handler type. The node performs no token check on this route; see `docs/SECURITY-MODEL.md`. |
| `POST /tools/call` | `http` | Runs one tool directly, without the reasoning loop. Same authentication as `POST /jobs`. |
| `GET /switches` | none (read route) | The switch inventory with the value in force for each switch (section 2.9). |
| `POST /channel/engineer/message` | `engineer` | The optional engineer channel (`lib/crane/channels/engineer_endpoint.ex`). Off unless enabled. Bearer-checked by the node. |
| `/mcp` | `mcp` | The optional MCP server (`lib/crane/mcp/`). Off unless enabled. Bearer-checked. A tool call through MCP goes straight to the tool runner, not through the reasoning loop. |
| chat-bot adapter | `telegram`, `telegram_operator` | Optional and experimental (`lib/crane/channels/telegram.ex`). Off unless a bot token is configured. |

In the shipped container topology every HTTP request first passes the gateway, which requires a
bearer token (see `docs/SECURITY-MODEL.md`).

### 2.2 Intake

Chat-style channels (operator conversation, engineer, chat-bot) call one function: `Crane.Channels.Intake.process/2`
(`lib/crane/channels/intake.ex`). Intake splits a message into units, decides for each unit
whether it needs a job, adds the recent conversation for channels that keep conversation memory
(`lib/crane/channels/conversation_ledger.ex`), and enqueues a job with handler
`Crane.Jobs.LlmReact`. It then waits for the job, polling its step budget, and extracts the reply
from the job's final `done` turn.

`POST /operator/tasks` and `POST /tasks` do not use Intake. Each creates a board item
(`lib/crane/address_board.ex`) for the goal and enqueues an `llm_react` job directly, on the
channel named in the table above. The CLI then polls `GET /jobs/<id>/events` and the board item
for the outcome. Board items created this way stay `pending` on the board after the job is done.

### 2.3 The job

`Crane.JobQueue.enqueue/3` (`lib/crane/job_queue.ex`) creates a job:

1. It assigns a job id and registers a **step budget** (`lib/crane/step_budget.ex`), the maximum
   number of loop steps the job may take.
2. It notes the job with the cascade guard (`lib/crane/cascade_ledger.ex`,
   `lib/crane/governance/cascade_guard.ex`), which watches for runaway trees of jobs.
3. It asks the audit committee's freeze (`lib/crane/auditor/freeze.ex`) whether the job may
   start. A frozen job is held, not dropped.
4. It starts one `Crane.JobWorker` process for the job under a `DynamicSupervisor`. There is one
   process per job; there is no worker pool.

The worker sends itself a `:step` message, calls the handler's `handle_step/2` once per step, and
stops when the handler returns `done` or `error`, or when the step budget is spent. While an
auditor freeze is active, a running job pauses at its next step boundary and continues when the
freeze is lifted.

Every lifecycle change is appended to the stream `job:<id>`: `enqueued`, `started`, `done`,
`error`, `killed`, `exceeded`, `parked`, `resumed`, `awaiting`, `paused_by_freeze`,
`resumed_after_freeze`, and related events.

### 2.4 The reasoning loop

The handler for ordinary work is `Crane.Jobs.LlmReact` (`lib/crane/jobs/llm_react.ex`). It is a
ReAct-style loop over a JSON text protocol. It does not need a model with native tool calling.

One step:

1. **Build the prompt.** `Crane.LlmPrompt.build_messages_fit/5` (`lib/crane/llm_prompt.ex`)
   assembles the actor's context (its soul and role notes, `lib/crane/actor_context.ex`), the
   catalogue of tools this job's channel may use, recalled lessons, and the job's turns from the
   context buffer, fitted to the model's context size.
2. **Call a model** chosen by role (section 9).
3. **Parse the action.** The model must answer with a JSON object with the keys `thought`, `tool`
   and `params`. The parser is lenient: it strips reasoning tags and code fences and extracts the
   first balanced JSON object. Output it cannot parse is fed back to the model as an error.
4. **Run the tool** through the tool runner (section 2.5).
5. **Record the observation** in the context buffer, and continue.

The job ends when the model calls the reserved tool `done` with a `result` and a status
(`complete`, `partial` or `blocked`; `lib/crane/jobs/done_status.ex`).

### 2.5 Tool calls and the permission gate

`Crane.ToolRunner.call/4` (`lib/crane/tool_runner.ex`) runs a tool:

1. It resolves the tool name to a module through the actor directory. An unknown name returns a
   `not_found` error.
2. It appends a `tool_call` event to `job:<id>`.
3. It asks the gate: `Crane.Mandate.Gate.decide_for_job/4` (`lib/crane/mandate/gate.ex`). Then it
   checks delegation depth (`lib/crane/delegation/authority.ex`).
4. A denial is returned to the model as an error and recorded as a `tool_result` with
   `denied: true`. Nothing runs.
5. An admitted call runs the module's `execute/1`, and the result is appended as a `tool_result`.

The gate's rules are in `docs/GOVERNANCE.md`.

### 2.6 The report checks

When the model calls `done`, the loop checks the report before accepting it:

| Check | File | What it does | On failure |
|---|---|---|---|
| Done status | `lib/crane/jobs/done_status.ex` | Normalises the declared status to `complete`, `partial` or `blocked`. | An unstated status counts as a completion claim. |
| Report check | `lib/crane/jobs/report_check.ex` | Compares the report text with the job's own record: claimed denials against tool results, claimed completion, numbers and tool outputs, claimed effects against the effects the job actually had. | A contradicted report is sent back to the model to redo (`report_rework` event). If it still contradicts, the accepted reply carries a disclosure note and a gap is recorded. |
| Verification gate | `lib/crane/jobs/verification_gate.ex` | Asks whether the job used a verification tool when one was available. | An unverified completion is recorded as a gap. It does not block the reply. |
| Sourced numbers | `lib/crane/jobs/number_provenance.ex` | Finds numbers in the report that no tool output supports. | Records a `numbers_unsourced` event. Its default mode only records. |
| Source claims | `lib/crane/source_claims.ex` | Annotates claims about sources in the result text. | Annotation only. |

### 2.7 The reply

For Intake channels, the waiting Intake call reads the job's final `done` observation from the
context buffer and returns it to the channel adapter, which sends it. For `POST /operator/tasks`,
the CLI reads the outcome from the job's events: the final `done` event (the one whose payload has
`steps`) carries `answer`, the reply text, cut at 60,000 characters with `answer_truncated: true`
when it was cut (`lib/crane/job_queue.ex`).

After a job ends, the context worker (`lib/crane/context_worker.ex`,
`lib/crane/trajectory_extractor.ex`) may extract a lesson from the job (section 8).

### 2.8 What waits on the operator

When a job cannot go on until a person decides (a petition seated on the operator, a vote the
operator must cast) or when something a person should look at has happened, the code calls
`Crane.Attention.blocked/1` or `Crane.Attention.needs_clarification/1` (`lib/crane/attention.ex`).
Each call appends one event to the `attention` stream and pushes one message to the outbox of the
responsible principal (`Crane.Principals.responsible/0`, `lib/crane/principals.ex`): the engineer
when the engineer channel is enabled, otherwise the operator. The same rule picks the default
arbiter, assignee or addressee wherever the code would otherwise name the engineer.

An outbox (`lib/crane/channels/outbox.ex`) is one JSON file per principal under
`/data/outbox`. It keeps at most 500 messages. When a push goes over the limit, acknowledged
messages are dropped oldest first; an unacknowledged message is never dropped, and going over the
limit with only unacknowledged messages is logged as an error. A message's text is cut at 8,000
characters and ends in ` [truncated]`. An outbox file that cannot be read at start is renamed
`<file>.unreadable-<time>` and the outbox starts empty.

`GET /operator/pending` lists what waits on the operator: open sign-offs and petitions seated on
the operator, pipelines whose arbiter is the operator, board items addressed to the operator (and
to the engineer while no engineer is configured), and unacknowledged outbox messages. Each list
is cut at 200 entries, and `counts.truncated` says when one was cut. `./crane inbox` prints these
lists; `./crane decide` casts a position. How the operator decides is in `docs/GOVERNANCE.md`,
section 8.

### 2.9 Switches

Every mode-style switch (an environment variable or application key that turns a mechanism on,
off or record-only) is one row of the inventory in `lib/crane/switches.ex`: environment variable,
application key, allowed values, default with no configuration, the value in force, what it gates
and its class (about 120 rows). `GET /switches` returns it from a running node. `docs/SWITCHES.md`
is generated from the same table by `mix crane.switches.doc`, and a test keeps the two equal.

## 3. Processes and what each owns

The application module is `lib/crane/application.ex`. Before the supervision tree starts it makes
the BEAM process non-dumpable (`lib/crane/runtime/hardening.ex`, `c_src/crane_prctl.c`) and
creates shared ETS tables. The top supervisor is `one_for_one`. Its children, in start order:

| # | Child | Owns |
|---|---|---|
| 1 | `Crane.PersistenceSupervisor` | The Ecto repository, the event store initialiser and `Crane.EventStore`, and the task supervisor that performs event appends. |
| 2 | `Crane.Initiatives` | Initiatives (long-running goals), persisted in `/data/initiatives.json`. |
| 3 | `Crane.CoreSupervisor` | Registries; the step budget; budgets and the cost ledger (`StepBudget`, `LlmBudget`, `VendorBudget`, `ResourceBudget`, `CostLedger`, vendor health and spend cap); the audit gate and the guards (cascade, kill, grant, override); the context buffer; permission switches; the actor directory (`Crane.ExpertiseDirectoryServer`); data stores; the governance pipeline server and its companions; groups; the need router (`Crane.Trace.Router`); the change ledger (`Crane.Evolution.Ledger`); workshops; the mandate and privilege registries; the orchestrator engine; the improvement sweeps, curiosity loop, daily evolution session and memory reconciler; the operator's and the engineer's outboxes. |
| 4 | `Crane.IntelligenceSupervisor` | The local embedding model (`Crane.EmbeddingServer`), the context worker, the discovery index. |
| 5 | `Crane.JobQueue` | Job worker processes. |
| 6 | `Crane.Auditor.Supervisor` | The audit committee. |
| 7 | `Crane.AddressBoard` | The board of work items (`/data/blackboard.json`). |
| 8 | `Crane.Orchestrator.WatchSeat` | The periodic watch seat (off by default; see `docs/COMPONENTS.md`). |
| 9 | `Crane.Planes` | Planes (section 11). |
| 10 | `Crane.GlobalSoul` | The global soul document (section 5.4). |
| 11 | Cost baseline review, channel characterisation sweep, code builder | Background reviews. |
| 12 | Conditional children | The HTTP server (on unless `:http_server` is false); phase shadow (off unless `PHASE_SHADOW` is set); the chat-bot channel supervisor (only with a bot token); the petition watch (on by default). |

After the tree starts, the node runs database migrations, replays the capability-gap policy, and
logs an audit of its storage locations (`lib/crane/persistence_paths.ex`).

Most stateful processes keep their state in ETS and rebuild it at boot by replaying recent events
from the event store.

## 4. The event store

The event store is the single record of what the system did.

- **Backend.** Postgres, through the Elixir `eventstore` library (`lib/crane/event_store.ex`,
  `lib/crane/event_store/initializer.ex`). The schema is created at boot.
- **Append.** `Crane.EventLog.append(stream, type, payload, opts)` (`lib/crane/event_log.ex`) is
  the one append call. It is asynchronous: the caller does not wait for the write. The write goes
  through `Crane.DurableLog.append_durable` (`lib/crane/durable_log.ex`), which adds correlation
  and causation ids.
- **Outage.** While Postgres is unreachable, events are buffered in
  `/data/eventlog_fallback.ndjson` (`lib/crane/event_log/fallback_buffer.ex`). A consistency
  checker runs in the core supervisor (`lib/crane/event_log/consistency_checker.ex`). The buffer
  holds at most 1,000 events and is mirrored to the file, which is reloaded at start. A timer
  replays the oldest entry with exponential backoff. When the buffer is full the oldest entry is
  dropped and counted. An entry whose error is permanent is retried three times and then moved to
  a quarantine file, so the rest of the queue can drain. `GET /health` reports the pending,
  dropped and quarantined counts. A long outage therefore can lose events.
- **Streams** are named `domain` or `domain:subtype`. Examples: `job:<id>` (job lifecycle, tool
  calls and results), `budget:<id>`, `governance`, `governance:traces` (needs),
  `governance:global_soul`, `evolution:changes` (the change ledger), `auditor:public` (auditor
  acts), `improvement:capability_gaps`.
- **Where state lives.** All files live under the data root, `CRANE_DATA_ROOT` (default `/data`).
  At boot the node audits its storage locations (`lib/crane/persistence_paths.ex`), and `GET
  /health` carries `persistence {ok, not_persistent, at_risk, unwritable, ...}`. A memory-backed
  filesystem such as `/tmp` does not count as persistent. The defaults:

  | State | Default path |
  |---|---|
  | Board, initiatives, planes | `/data/blackboard.json`, `/data/initiatives.json`, `/data/planes.json` |
  | Pipelines | `/data/governance/pipelines.json` |
  | Context history, conversations | `/data/context-history`, `/data/context-history/conversations` |
  | Actor documents, notebooks, bulletins | `/data/actors` |
  | Global soul | `/data/governance/global-soul` |
  | Priors | `/data/reflexion/priors.jsonl` |
  | Audit log, audit committee store | `/data/audit`, `/data/auditor` |
  | Event-log fallback buffer | `/data/eventlog_fallback.ndjson` |
  | Context capsules | `/data/capsules` |
  | Channel inbox, outboxes | `/data/channel-inbox`, `/data/outbox` |
  | Published scripts, evolution reports | `/data/governance/scripts`, `/data/governance/evolution/reports` |

  The write workspace for jobs is `/data/artifact-features` and `/tmp`. Individual paths can be
  overridden by environment variables named in `config/runtime.exs`. The event store itself is in
  Postgres, not under the data root. Without `DATABASE_URL` the node runs with no store: there is
  no default database credential.
- **Replay limits.** Processes that rebuild state from the store read a bounded number of recent
  events (for example, the change ledger reads at most 20,000 and logs a warning when the window
  fills). State older than the window is not rebuilt. This is a mechanism that can drop state; it
  is stated here so a reader does not assume unbounded replay.

There is no curated list of event types in this version; the code that appends an event is
its definition.

## 5. Actors as documents

### 5.1 The soul

An actor is defined by one file, `soul.md`. The file has two parts:

- **Front matter** between `---` lines: machine-read fields. Common fields are `id`, `type`
  (`tool`, `specialist`, `service`, `channel`, `worker-profile`, `store`), `role`, `capabilities`,
  `tags`, `neighborhood` (the actors and tools it works with), `agency_level`, `status`, `module`
  (for tool actors), and vote records (`votes`, `agency_votes`).
- **Body**: prose instructions in Markdown. The body is placed in the prompt of every job that
  runs under that actor.

Two parsers read souls: `Crane.ExpertiseDirectoryServer` (`lib/crane/expertise_directory_server.ex`)
and `Crane.SoulUpstream.parse/1` (`lib/crane/soul_upstream.ex`).

`agency_level` 0 means the actor does not act on its own behalf: tool actors and channel actors
are at 0. Specialists with `agency_level` 1 or higher run jobs under their own identity and may
propose changes (`docs/SELF-EVOLUTION.md`).

### 5.2 Where souls live

- **Baked souls** ship in the image under `priv/actors/<id>/soul.md`. This version ships 86 actor
  documents: 55 tool actors, 15 specialists, and service, channel, worker-profile and store actors.
- **Runtime souls** live under `/data/actors/<id>/soul.md` on the data volume. On the first boot
  the node copies every baked soul there. On later boots it copies only actors that are new in the
  image.
- Notebooks, bulletins and role notes of an actor are files in the same runtime directory.

### 5.3 How a baked soul and a runtime soul interact

When the image carries a newer version of a soul that already exists at runtime, the node does not
overwrite the runtime soul. It stages the baked version as a candidate
(`/data/actors/<id>/versions/upstream.md`, `Crane.SoulUpstream.stage/3`).

**Adoption** is the merge of a staged candidate into the live soul
(`Crane.SoulUpstream.adopt/4`). It emits `soul_adopted` or `soul_adoption_failed` on the
`governance` stream. The merge keeps **runtime-owned fields** from the live soul (for example
`neighborhood`, `connections`, `agency_level`, `status`, `votes`; the list is `@runtime_owned` in
`lib/crane/soul_upstream.ex`) and takes every other field and the body from the candidate.

When adoption happens:

- Tool actors are adopted automatically at every boot.
- Other actors are adopted automatically only during the first reconciliation (before the marker
  file `.soul-upstream-reconciled` exists on the data volume), and only if the soul is not
  **governed** (it has no archived versions and no promotion record).
- A governed soul keeps its runtime version until an explicit adoption.

### 5.4 The global soul

`priv/global/soul.md` is a document shown to every actor. It is protected: at runtime it is
copied to `/data/governance/global-soul`, and changes to it are amendments decided by a vote
(`global_soul:amend`) and recorded on `governance:global_soul` (`lib/crane/global_soul.ex`).

## 6. Tools

### 6.1 The contract

A tool is an Elixir module that implements the behaviour `Crane.Tool` (`lib/crane/tool.ex`):

- `describe/0` returns the name, a description, the parameters, and optionally capabilities, a
  neighbourhood and examples. The catalogue shown to models is built from it.
- `execute/1` takes a parameter map and returns `{:ok, value}` or an error tuple.
- `manifest/0` (optional in the behaviour, required in practice) returns a
  `Crane.Tool.Manifest` (`lib/crane/tool/manifest.ex`).
- `normalize_params/1` and `repeat_key/1` are optional.

### 6.2 The manifest and reach

The manifest declares what the tool may **reach**: a list of reach classes such as `:pure`,
`:filesystem_read`, `:filesystem_write`, `:shell`, `:code_exec_sandboxed`, `:governance` or
`:network_egress`. The classes and their tiers are defined in
`lib/crane/permissions/reach.ex`. A tool's tier is the highest tier among its classes. A tool with
no manifest is **unclassified**, and the gate denies it on every gated channel.

The manifest may also declare **locks**: parameter patterns that raise the requirement for one
kind of call (for example, `code_act` with the `network` capability needs a mandate). See
`docs/GOVERNANCE.md`.

### 6.3 Registration

A tool is reachable when a tool actor names its module: `priv/actors/<name>/soul.md` with
`type: tool`, `agency_level: 0` and `module: Crane.Tools.<Name>`. The directory also has a
built-in map of tool actors (`@builtin_tool_actors` in `lib/crane/expertise_directory_server.ex`).
This version ships about 75 tools in `lib/crane/tools/`. There is no web-fetch tool and no MCP
client.

## 7. Capability lookup

An actor that needs a capability calls `find_capability` (`lib/crane/tools/find_capability.ex`).
The lookup tries, in order:

1. **Connection.** A declared working relation from the asking actor to another actor for this
   capability (`lib/crane/connections.ex`; relation types `delegate`, `evaluate`, `maintain`,
   `consult`, `notify`).
2. **Neighbourhood.** Actors and tools that the asking actor's neighbourhood names, and those
   learned from use: `lib/crane/tool_bonding.ex` records which tools and actors are used together.
3. **Index.** A search over the directory that fuses a lexical rank with embedding similarity
   (`lib/crane/discovery.ex`, `lib/crane/discovery/`, `lib/crane/retrieval/fusion.ex`).
4. **Honest "nothing".** If no candidate is confident, the tool says so. It does not substitute a
   near match. The miss is recorded as a `capability_gap` event on
   `improvement:capability_gaps` and passed to the gap policy (`lib/crane/needs/spawn_policy.ex`),
   where repeated gaps can become a need (`docs/SELF-EVOLUTION.md`).

## 8. Memory

| Carrier | File | What it holds |
|---|---|---|
| Context buffer | `lib/crane/context_buffer.ex` | The turns of each running job, in ETS. When a job reaches 256 turns, the oldest 50 non-plan turns are cut and replaced by a summary checkpoint (`lib/crane/compaction.ex`). Plan turns are never cut. |
| Context history | `lib/crane/context_history.ex` | The cut turns, written as files under `/data/context-history` (`CONTEXT_HISTORY_PATH` overrides). They survive a restart of the container as long as the data volume does. |
| Context index | `lib/crane/context_index.ex` | Chunks of job context in the Postgres table `context_chunks` with a vector column. |
| Notebooks | `lib/crane/actor_notebook.ex` | Per-actor notes of kind `lesson`, `problem`, `solution`, `todo`, with a cap per kind, in `/data/actors/<id>/notebook.jsonl`. |
| Lessons | `lib/crane/context_worker.ex`, `lib/crane/trajectory_extractor.ex`, `lib/crane/reflexion/` | After a job, a lesson may be extracted (about one model call per job). Relevant lessons are retrieved into later prompts (`Crane.Reflexion.Retrieval`). The switch is `CRANE_MEMORY_LESSONS` (`memory.lessons` in `crane.yaml`, `lib/crane/lessons.ex`): off stops extraction and retrieval, costs no model calls, and keeps the lessons already stored. |
| Conversation memory | `lib/crane/channels/conversation_history.ex`, `lib/crane/channels/conversation_ledger.ex` | Per-sender transcripts for chat channels, added to the next job's goal. |
| Context capsules | `lib/crane/tools/context_capsule.ex` | A structured snapshot an actor writes to `/data/capsules`. |
| Embeddings | `lib/crane/embedding_server.ex` | A small text-embedding model run inside the BEAM (Bumblebee and Nx). It is downloaded when the image is built (`CRANE_BAKE_EMBEDDINGS`); the running container has no network to fetch it. |

## 9. Model routing by role

The code chooses a model by **role**, not by name; no model identifier appears in `lib/`. The
roles an install configures in `crane.yaml` are `workhorse` (ordinary steps), `stronger` (critical
steps: file writes, code), `escalation` (only under a granted escalation), `small` (the watch
seat), `vision` (image input) and `audit` (the audit committee's seats). An unset role falls back
to another one; the fallbacks are resolved by the installer (`tools/crane_cli/export.py`).

At boot the node reads the installer's file (`lib/crane/config/overlay.ex`, `Crane.Config.Overlay.apply!/0`,
the first thing the node does). The file is named by `CRANE_CONFIG_JSON` (`runtime/config.json`,
schema version 1: providers, models, prices, roles, budget). Its rules:

- With no file configured the node has no provider, and a model call fails with "no provider
  configured". A file that is missing, unreadable, not JSON, of an unknown version or invalid
  stops the boot, with every problem listed.
- Each of `workhorse`, `stronger`, `escalation` and `small` names models on a single provider, but
  the four may use different providers; a stronger step or an escalation is sent on that role's own
  provider. `vision` and `audit` entries may mix providers. With no vision model configured, image
  input is refused with "no vision-capable model is configured".
- The audit committee always seats an odd number of models, between 3 and 9. A shorter list
  repeats models, and the reports say `diversity: degraded`. An even list drops its last seat.
- At most 32 providers; a model id has at most 200 characters.
- Every provider's credential is the value of `CRANE_GATEWAY_TOKEN`, the internal token the
  gateway checks (`docs/SECURITY-MODEL.md`, section 3).
- A provider can set `max_tokens_param: max_completion_tokens` in `crane.yaml` when its API rejects
  `max_tokens`.
- Without the installer, one OpenAI-compatible endpoint can be set by environment:
  `VENDOR_MODEL_API_URL` (the full completions URL), `VENDOR_MODEL_API_KEY`, `VENDOR_MODEL_NAME`,
  and the prices `VENDOR_MODEL_PRICE_INPUT_PER_MTOK`, `VENDOR_MODEL_PRICE_OUTPUT_PER_MTOK` and
  `VENDOR_MODEL_PRICE_CURRENCY` (`USD` by default). Without both prices the endpoint is refused.

Inside the node, models are drawn by tier (`lib/crane/vendor/model_tiers.ex`), priced by
`lib/crane/vendor/price_book.ex`, and called through `lib/crane/routed_completion.ex` and
`lib/crane/routing.ex`. Providers are reached over one of two wire formats: an OpenAI-compatible
chat-completions API or the Anthropic Messages API; the Anthropic wire is an ordinary provider.
Every provider's base URL points at the gateway (`http://gateway:8787/p/<provider-id>`), which adds
the key.

A model without a price is refused: `Crane.Vendor.PriceBook` returns `unpriced_model`, and the
vendor tool refuses the call.

## 10. The cost ledger

`Crane.CostLedger` (`lib/crane/cost_ledger.ex`) records the cost of every metered call and keeps
spend envelopes (daily, weekly, monthly) and a burn-rate line.

- Modes: `enforce` (a call over an envelope is refused), `alert` (it is allowed and an alert is
  raised), `observe` (it is recorded only). The install sets the mode from `budget.mode` in
  `crane.yaml` through `CRANE_COST_LEDGER_MODE`. The installer's default and the node's default with no configuration are both `enforce`.
- Above the burn-rate line (spend in the last hour), metered calls are refused until the rate
  falls, in both `enforce` and `alert` modes; in `observe` mode the breach is only recorded. The
  check takes no channel: interactive and scheduled work are held alike. The budget windows are
  UTC: the weekly window is the ISO week. The ledger derives the envelopes from
  `budget.monthly_usd` (weekly is 35 % of monthly, daily is 30 % of weekly), and
  `budget.hourly_burn_usd` sets the burn-rate line. Local compute is not priced unless the
  application setting `local_gpu_second_micro_usd` of the cost ledger is configured.
- A separate call-count breaker (`lib/crane/vendor_budget.ex`) caps calls per window across all
  providers (`budget.calls_per_2h`).
- The gateway keeps its own independent daily call cap (`egress.gateway_calls_per_day`). It does
  not trust the node's ledger.
- `lib/crane/resource_budget.ex` is not money: it assigns step caps to jobs by contention.

## 11. Planes

A **plane** is a named group of actors with its own bindings and an optional overlay of
parameters (`lib/crane/plane.ex`, `lib/crane/planes.ex`, `lib/crane/plane_resolver.ex`,
`lib/crane/plane_overlay.ex`). Planes are data, persisted in `/data/planes.json`.

- An overlay may set `params`, `priors` and `behavior`. It may not set agency levels, souls, tool
  grants or capabilities (`@forbidden_overlay_keys`).
- A child plane may only narrow its parent.
- The resolver picks the active plane with the most specific binding and refuses a tie.
- This version ships one built-in plane, `self-improvement`. A plane's member list is the default
  electorate for petitions of its members (`docs/GOVERNANCE.md`).

## 12. Directory map of `lib/crane/`

Top-level files in `lib/crane/` hold single modules (for example `application.ex`, `router.ex`,
`job_queue.ex`, `tool_runner.ex`, `trace.ex`, `evolution.ex`). Among them: `attention.ex` (tells a
principal that something waits on them), `principals.ex` (operator and engineer; who is
responsible), `switches.ex` (the switch inventory), `sandbox.ex` (whether the kernel fence is
required and available), `lessons.ex` (the lessons switch) and `clarification_router.ex` (routes
a question a job cannot answer itself). The subdirectories:

| Directory | Contents |
|---|---|
| `auditor/` | The audit committee: seats, sessions, committee tally, docket, powers, freeze, scheduler, reports. |
| `channels/` | Channel adapters and intake: intake, the operator and engineer endpoints, the outbox (`outbox.ex`, one per principal), chat-bot adapter, conversation history and ledger. |
| `config/` | `overlay.ex`: reads the installer's `config.json` at boot (section 9). |
| `code/` | The pipeline for proposed source changes: builder, gates, judge, ladder, source reading. |
| `connectors/` | The connector error log. |
| `context/` | Context envelope and provenance stamps (channel, conversation, scope). |
| `cost_ledger/` | Cost alerts. |
| `data_store/` | Actor-created Postgres data stores under a restricted database role. |
| `delegation/` | Delegation depth limits. |
| `discovery/` | The capability index: corpus, lexical rank, embedding index, fit. |
| `event_log/` | The fallback buffer and the consistency checker. |
| `event_store/` | Event store initialiser and serializer. |
| `evolution/` | The change ledger, the doors, self-review, the daily session, survey and report. |
| `experiment/` | Statistics and treatment assignment for experiments. |
| `experiments/` | Behavioural scenarios (back-pressure, crash recovery, loop halt) runnable on a node. |
| `global_soul/` | Intake of amendments to the global soul. |
| `governance/` | The pipeline, positions, wake, guards (cascade, grant, override), code proposals, soul patches, spawn proposals, admission, the governance ledger. |
| `improvement/` | Sweeps, gap detection, the curiosity loop, audit follow-up, routine forms, memory reconciliation, the reflexion bridge, economic experiments. |
| `inquiry/` | Answering inquiries between actors. |
| `introspection/` | An audit of introspection candidates. |
| `jobs/` | Job handlers (`llm_react`, `reason_act`) and the report checks. |
| `llm_prompt/` | The history view used by the prompt builder. |
| `mandate/` | Mandates, petitions, privileges, strength tiers, standing review, operator sign-off, the gate. |
| `mcp/` | The MCP server endpoint. |
| `memory_contradiction/` | Detection of contradicting memory records. |
| `naming/` | Naming hints for actors and tools. |
| `native/` | The NIF wrapper for process hardening. |
| `needs/` | Capability-gap bookkeeping: gap notices, gap names, spawn policy, build attempts. |
| `operator/` | The operator's console (`console.ex`: what waits on the operator and recording the decision), directives and pushback. |
| `orchestrator/` | The plan engine (decomposition into sub-goals; experimental) and the watch seat. |
| `permissions/` | Channel policy, reach classes, switches, write scopes, workspace roots, channel characterisation. |
| `plugs/` | The network-origin plug. |
| `priors/` | The priors store and its admission. |
| `reflexion/` | Lesson retrieval and tagging. |
| `rescue/` | The read-only troubleshooting tool (`./crane rescue`). |
| `retrieval/` | Reciprocal-rank fusion. |
| `routing/` | Model routing: allocation, criticality, feedback. |
| `runtime/` | Clock, process hardening, spawn-failure handling. |
| `schemas/` | One legacy Ecto schema. |
| `source_index/` | An index of the node's own source, read by the `source_read` tool. |
| `tool/` | The tool manifest, locks, concurrency, path resolution, reach audit. |
| `tools/` | The tool modules. |
| `trace/` | Needs: activation, the gradient router, allowance, frame grants, staffing. |
| `vendor/` | Providers: catalogue, model tiers and registry, price book, health gate, spend cap. |
| `vendor_budget/` | Call classes for the call-count breaker. |
| `workshop/` | Workshop goal, server and supervisor. |

## 13. Glossary

| Term | Meaning |
|---|---|
| **actor** | A participant in the system, defined by a soul. Jobs run under an actor's identity. |
| **activation** | A job launched to answer a need under one actor (`lib/crane/trace/activation.ex`). Runs on the channel `activation`, or `activation_ext` for needs of external origin. |
| **adoption** | Merging a staged upstream version of a soul into the live soul (section 5.3). |
| **agency level** | A soul field. 0: the actor does not act on its own behalf (tools, channels). 1 or more: it runs its own jobs and may propose changes. |
| **allowance** | The daily budget of need activations and workshops (`lib/crane/trace/allowance.ex`). |
| **arbiter** | A single decider seated when a petition's electorate is too small to vote. |
| **audit committee** | An odd number of model seats (three by default) that review the docket and may use a closed set of levers (`lib/crane/auditor/`). |
| **board** | The list of work items (`lib/crane/address_board.ex`). |
| **cascade guard** | The guard that holds a runaway tree of jobs (`lib/crane/governance/cascade_guard.ex`). |
| **channel** | A named way into the node with its own permission policy. |
| **closer** | The actor that confirms or closes needs for a plane (`board-closer`). |
| **docket** | The list of acts the audit committee must review (`lib/crane/auditor/docket.ex`). |
| **door** | The one decision path for one kind of self-change (`lib/crane/evolution/doors/`). |
| **electorate** | The actors entitled to cast positions on a pipeline. |
| **frame grant** | A standing privilege that gives a builder actor its working tools only inside its own activation job (`lib/crane/trace/frame_grants.ex`). |
| **freeze** | An auditor act that holds new work and pauses running jobs at a step boundary (`lib/crane/auditor/freeze.ex`). |
| **gate** | The permission check before every tool call (`lib/crane/mandate/gate.ex`). |
| **gateway** | The separate container that holds provider keys, checks inbound tokens and is the node's only route out. |
| **job** | One run of a handler (usually the reasoning loop) with a step budget and an event stream `job:<id>`. |
| **ledger** | Unqualified, in these documents: the change ledger of self-evolution (`lib/crane/evolution/ledger.ex`). The **cost ledger** is the spend record (`lib/crane/cost_ledger.ex`). |
| **mandate** | A time-limited permission for one holder to perform one action on a matching instance (`lib/crane/mandate.ex`). |
| **need** | A durable record that something is missing or wrong. Implemented as a **trace** (`lib/crane/trace.ex`). |
| **operator** | The person who owns an install. |
| **engineer** | An optional external engineering agent or person with its own authenticated channel. |
| **concierge** | The channel actor that answers on chat channels. |
| **origin** | Where a need's text came from: `internal`, `operator` or `external` (`lib/crane/trace.ex`). |
| **petition** | A request for a mandate that opens a vote (`lib/crane/mandate/petition.ex`). |
| **pipeline** | A recorded decision: proposal, positions, tally, enactment (`lib/crane/governance/pipeline.ex`). |
| **plane** | A group of actors with bindings and a parameter overlay (section 11). |
| **position** | One voter's recorded stance on a pipeline: `assent`, `dissent` or `abstain`, with a written defence. |
| **privilege** | A standing grant of an action to a holder, without expiry, revocable (`lib/crane/mandate/privilege.ex`). |
| **reach class** | A declared kind of effect of a tool. Each class belongs to a tier: `open`, `append`, `trusted`, `locked`. |
| **readback** | A later count in the event store that checks whether an enacted change had its intended effect. |
| **soul** | The Markdown document that defines an actor: front matter plus body. |
| **specialist** | An actor with agency that runs its own jobs. |
| **step budget** | The maximum number of loop steps a job may take. |
| **steward** | The specialist that plans the daily evolution session. |
| **tool actor** | An actor of `type: tool` whose soul names a tool module. |
| **trace** | The data type of a need. "Trace" and "need" name the same thing. |
| **workshop** | A small temporary group of actors convened around one need, with an adversarial seat (`lib/crane/workshop.ex`). |
