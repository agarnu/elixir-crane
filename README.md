# crane

**A self-hosted multi-agent system that governs its own actions and can change itself — with
every permission, vote and self-change on the record.**

crane runs a population of actors (planners, specialists, tools, services) on your machine,
against your own model providers. An actor is a document, not a class. Nothing an actor does
reaches a file, a shell or a model without passing a permission gate that refuses by default. What
the gate allows is decided by recorded votes. And when the system notices something it cannot do,
it can build the missing piece itself — a script, a role note, an edit to an actor's document —
through the same governance, and you can read afterwards exactly what changed and who decided.

> **Status: 0.1.0, a first functional prototype.** It is the public derivation of a private
> system that ran for one person for about five months. This port is new, large, and has been
> exercised far less than the mature agent frameworks you may know. Read
> [Limitations](#limitations-read-this-before-you-rely-on-it) before you rely on it.

- Written in Elixir (OTP), event-sourced on PostgreSQL. Runs in three containers.
- Works with any OpenAI-compatible endpoint (Ollama, llama.cpp, vLLM, LM Studio, OpenRouter, …)
  and with Anthropic's API. Models are assigned to **roles**, never hard-coded.
- Licence: AGPL-3.0-only, with attribution terms ([NOTICE](NOTICE)).

---

## What it is, and what it is not

**It is** a general-purpose framework for work that benefits from several cooperating agents and
from a system that improves with use: you give it goals over an HTTP API or a command line; it
plans, delegates, uses tools, checks its own reports against what its tools actually returned,
and remembers. Over time it is meant to grow into what *you* need: it records the gaps your
requests expose and works on them between requests, within a budget and a level of autonomy you
choose.

**It is not** a library you embed in an application, a chat UI, a low-latency task runner, or a
domain product. It has no web browsing tool in this version, cannot consume tools from external
MCP servers yet, and does not generate images.

If you want the shortest path from "I have an API key" to "an agent did a task", a simpler
framework will serve you better. crane is for people interested in how a population of agents can
be *governed* and can *evolve* without a human approving every step — and who want to run that
on their own hardware and see every decision.

## What is different here

Each point says what the mechanism is, and what stands behind it. "The prototype's record" means
the event store of the private system this was derived from.

1. **Actors are documents.** Every actor — a specialist that reasons, a tool, a store, the
   persona that talks to you — is a markdown file with a small header (`priv/actors/<id>/soul.md`).
   The runtime animates it with jobs. Documents are versioned; a new version is adopted at the
   actor's discretion or through a governed edit, not by redeploying code.
   *Behind it:* about a hundred such documents ran the prototype.
2. **A permission gate that fails closed, fed by recorded votes.** Every tool declares what it
   can reach. A call the caller holds no mandate for is refused. Mandates are granted by a
   pipeline — proposal, electorate, reasoned positions, tally — in which the actors affected
   vote, and the operator's standing is a recorded position rather than a silent override.
   *Behind it:* thousands of gate decisions and 140 reasoned votes (for and against) in a month
   of the prototype's record.
3. **A loop for self-change with one door per kind of change.** A need is written down; a
   gradient decides who is asked (the actor it concerns, then those who declared an interest,
   then neighbours, then a workshop of three actors plus an adversarial seat); the answer is a
   typed change handed to its door (publish a script after a peer vote; a role note; an edit to
   an actor's document through an in-system arbiter; closing the need with evidence). The runtime
   carries out only what its door passed, checks the result, and records it for later readback.
   *Behind it:* one night's trial in the prototype on a copy of its live state with real models,
   after an independent adversarial review whose findings were all fixed with replay tests. That
   is promising evidence, not a track record. See [docs/SELF-EVOLUTION.md](docs/SELF-EVOLUTION.md).
4. **Reports are checked against the trail.** Before a job's answer is delivered, the runtime
   compares what the answer claims with what the job's tools returned — unsupported numbers,
   claimed actions with no matching call, "done" without evidence — and sends it back for rework
   or marks it.
   *Behind it:* these checks fired thousands of times in the prototype's record.
5. **An audit committee inside the system.** Three seats review a daily docket of emergency-class
   acts and self-changes, and hold levers (pause, stop a job, revoke a privilege, override a
   vote) that mostly need a majority. It can switch self-evolution to record-only.
   *Behind it:* real corrective acts in the prototype's record. With one configured model, all
   three seats are that model, and every report says so.
6. **Everything is an event.** Jobs, tool calls, votes, mandates, self-changes and audits are
   rows of one event store. The troubleshoot command reads it even when the node is down.
7. **The application cannot reach the network.** Provider keys live in a small gateway
   container, which is the application's only route out and forwards only to the providers you
   configured.
8. **Switches you can see.** Mechanisms that are unproven ship switched off or in a record-only
   mode, and one inventory (`GET /switches`, [docs/SWITCHES.md](docs/SWITCHES.md)) lists every
   switch and its state. [docs/COMPONENTS.md](docs/COMPONENTS.md) says what is on, what is
   shipped but off, what was left out, and why.

## Limitations (read this before you rely on it)

Compared with widely used agent frameworks, crane is more ambitious in design and much less
battle-tested.

- **Maturity.** One private deployment, one operator, about five months. This public tree was
  derived from it by removing what was specific to that deployment; the removal itself is new
  and can have broken things that no test caught.
- **Tests.** The prototype's suite (about 13,000 tests) was used to check this port, but much of
  it replays private operational records and is not published. The tests that ship are a
  smaller set written or vetted for publication.
- **Size and learning curve.** Roughly 220,000 lines of Elixir. The code was ported without its
  original comments; module docs were regenerated from the code, and the design reasoning lives
  in `docs/`. Expect to read code.
- **Cost and speed.** Governance and self-checks cost model calls. A simple request takes more
  calls here than in a single-agent loop. Nothing streams.
- **Model protocol.** The reasoning loop asks the model for one JSON object per step instead of
  using native function calling. That works with any chat model, and weak models fail at it:
  the setup wizard probes for this, but small local models will struggle.
- **Self-evolution is young.** Three doors are on by default (scripts, role notes, closing
  needs) because they ran end to end in a trial; the others ship record-only. Changes to the
  system's own code are not enacted in this version at all.
- **One node, one operator.** No clustering, no multi-tenant separation, no web UI. The HTTP
  API is meant for the loopback interface.
- **Not built:** a web/fetch tool, an MCP client, a "bring your project" onboarding flow,
  group-governance modes, a stop-everything switch.
- **The operator console and the install layer are the newest code in the tree.**

The full list: [docs/LIMITATIONS.md](docs/LIMITATIONS.md).

**What was verified for this release.** The three containers were run on rootless podman with a
real hosted model. A two-step request through the whole path took about four seconds, and a
request that needed a locked tool opened a petition that showed in `./crane inbox`;
`./crane decide` passed it, and the parked job resumed and answered. With a small model that
happened in 2 of 5 plain tries and in 2 of 2 when the request said to ask for the mandate; in
the other tries the job reported that a mandate was needed and stopped. From inside the application
container a connection to a public address failed and external names did not resolve, and the code
sandbox reported `fenced`. `./crane doctor`'s probes passed on the healthy stack and its store
check failed, as it should, with the database stopped. The engineer channel and the MCP server had
a smoke test only.

**What was not.** `./crane up` and `compose.yaml` were not run as written: the verification
environment had no compose provider, so the same containers were started by hand with the same
images, flags and generated files, and each launcher command was run on its own. Docker, the
chat-bot channel and a local model server were not exercised at all.

## Quick start

You need Linux (or a Linux VM), a container runtime with compose (`podman` with
`podman-compose`, or `docker` with the compose plugin), about 4 GB of disk for the images and 6 GB of memory for the application container, and a model
endpoint: a local server or an API key.

```sh
git clone https://github.com/agarnu/elixir-crane && cd elixir-crane
./crane setup     # asks for your provider(s), suggests a model per role, asks your choices
./crane up        # builds the images, starts postgres + crane + gateway
./crane doctor    # checks the door, the providers, the closed perimeter and the store
./crane ask "List the tools you have and say in one line what each is for."
```

`./crane setup` writes `crane.yaml` (the one file you edit) and `secrets/`. Then:

```sh
./crane status    # health, spend, what the system is doing on its own
./crane inbox     # what waits for your decision
./crane decide <ref> assent --reason "..."   # decide it; the ref comes from inbox
./crane chat      # talk to it
./crane logs      # follow the node
./crane down      # stop (your data stays in named volumes)
```

Installation in detail, running a model server on the same machine, upgrading and backing up:
[docs/INSTALL.md](docs/INSTALL.md).

## Configuration: what you must set, and what is your call

`crane.yaml` has two parts, and the file says which is which.

**Required for the system to work:** at least one provider (its wire, base URL, key file, and a
price per model — crane refuses to call a model it cannot price) and a model for the `workhorse`
role. Other roles (`stronger`, `escalation`, `small`, `vision`, `audit`) fall back as documented.

**Your choices, with safe defaults:**

| Choice | Default | What you trade |
|---|---|---|
| `budget.mode` and amounts | hard caps, 20 USD a month | `alert` keeps work flowing past a cap and tells you; `enforce` stops |
| `autonomy.preset` | `guided` | `observe`: the system changes nothing about itself. `guided`: it answers its own needs through the proven doors and investigates its failures twice a day. `full`: more doors enact |
| `sandbox.code_act` | on, fenced | off: the system cannot write and test scripts, so it cannot build tools for itself |
| `memory.lessons` | on | about one extra model call per job |
| `egress.extra_domains` | none | anything you add is reachable from inside |
| engineer channel, MCP server, chat-bot | off | each is another door into the system |

Every key: [docs/CONFIGURATION.md](docs/CONFIGURATION.md). Connecting providers and how roles
are suggested: [docs/PROVIDERS.md](docs/PROVIDERS.md).

## How it works, in one screen

```
 you ── HTTP / CLI ──► gateway ──► crane ───────────────► postgres (event store, pgvector)
                         ▲            │  intake → job → reasoning loop
                         │            │      step: think → choose a tool → permission gate → run
                         │            │      end:  report checked against the tool trail
     model providers ◄───┘◄───────────┘  model calls leave only through the gateway
```

- **Jobs** are supervised processes; a job may delegate to up to eight children at once.
- **The gate** (`lib/crane/mandate/`, `lib/crane/permissions/`) decides every tool call.
- **Governance** (`lib/crane/governance/`) runs the votes; **the auditor** (`lib/crane/auditor/`)
  reviews.
- **Needs, workshops and doors** (`lib/crane/trace/`, `lib/crane/workshop/`,
  `lib/crane/evolution/`) are the self-change loop.
- **Actors** are in `priv/actors/`; what every actor shares is `priv/global/soul.md`.

Read next: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md), [docs/GOVERNANCE.md](docs/GOVERNANCE.md),
[docs/SELF-EVOLUTION.md](docs/SELF-EVOLUTION.md), [docs/SECURITY-MODEL.md](docs/SECURITY-MODEL.md).

## For AI agents reading this repository

Start with [AGENTS.md](AGENTS.md): the directory map, the invariants a change must keep, and the
checks to run. The documents under `docs/` are the description of record; where code and
documentation disagree, the code is right and the documentation has a bug.

## Research notes

Dated notes on what was measured while running crane, written with Claude: [research/](research/).

## Roadmap (what the author intends next; none of it is promised)

Consuming external MCP servers as governed tool actors; a web/fetch tool behind the gateway; a
"bring your project" onboarding flow; enacting the remaining doors as evidence accumulates;
shrinking the codebase toward the kernel that use has proven; publishing a larger test suite.

## Licence, citing, contributing

crane is free software under the **GNU Affero General Public License, version 3 only**, with
attribution terms under its section 7 stated in [NOTICE](NOTICE). You may use, modify and run it,
including commercially; if you modify it and let others use it over a network you must offer them
your source under the same licence, and you must keep the copyright, licence and attribution
notices. It comes with no warranty and no liability (sections 15–17). Documentation is CC BY-SA
4.0. Third-party material keeps its own licences
([THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)). Other licensing terms are available from the
copyright holder on request.

If you use crane in work you publish, please cite it ([CITATION.cff](CITATION.cff)) — a request,
not a licence condition.

Pull requests are not accepted yet; issues and discussion are welcome
([CONTRIBUTING.md](CONTRIBUTING.md)). Security reports: [SECURITY.md](SECURITY.md).
