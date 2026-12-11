# AGENTS.md

Guidance for AI coding agents working in or with this repository. It is just as useful to people.

## What crane is

- crane is a self-hosted, self-evolving multi-agent framework written in Elixir.
- Work runs as **jobs**: a reasoning loop asks a model for the next action and runs the chosen
  tool, until the model declares the job done.
- **Actors** are Markdown documents (`soul.md`); tools are actors too. Every tool call passes a
  fail-closed permission gate; extra permissions are decided by recorded votes.
- Everything is appended to an event store in Postgres. The system can change parts of itself
  through governed **doors**, checked by an audit committee.
- It runs as three containers: the application (no route out), Postgres, and a gateway that holds
  the provider keys and is the only way in or out.

Read `docs/ARCHITECTURE.md` first. Then `docs/GOVERNANCE.md`, `docs/SELF-EVOLUTION.md`,
`docs/SECURITY-MODEL.md` and `docs/COMPONENTS.md` as your change requires.

## Where things are

| Path | What it holds |
|---|---|
| `lib/crane/` | The application. One line per subdirectory: `docs/ARCHITECTURE.md`, section 12. |
| `lib/crane/application.ex` | The supervision tree. |
| `lib/crane/router.ex` | The HTTP API. |
| `lib/crane/tool.ex`, `lib/crane/tool/`, `lib/crane/tools/` | The tool contract, the manifest, the tool modules. |
| `lib/crane/permissions/`, `lib/crane/mandate/` | Reach classes, channel policy, operator switches, the gate, mandates, petitions. |
| `lib/crane/config/overlay.ex` | Reads the installer's `runtime/config.json` (`CRANE_CONFIG_JSON`) at boot: providers, prices, roles, budget. |
| `lib/crane/operator/`, `lib/crane/channels/operator_endpoint.ex` | The operator's console: what waits on the operator, recording the decision, directives and pushback. |
| `lib/crane/channels/outbox.ex`, `lib/crane/attention.ex`, `lib/crane/principals.ex` | The per-principal outbox, telling a principal that something waits, and who the responsible principal is (the engineer when enabled, otherwise the operator). |
| `lib/crane/switches.ex` | The switch inventory, rendered to `docs/SWITCHES.md` and served at `GET /switches`. |
| `lib/crane/sandbox.ex`, `lib/crane/lessons.ex` | Whether the kernel fence is required and available; the lessons switch. |
| `lib/crane/clarification_router.ex` | Routes a question a job cannot answer itself. |
| `config/config.exs`, `config/runtime.exs` | Application configuration and the environment variables the node reads. |
| `config/crane.example.yaml` | The commented example of the one file a user edits. |
| `priv/actors/<id>/soul.md` | Baked actor documents. |
| `priv/global/soul.md` | The global soul shown to every actor. |
| `priv/auditor/charter.md` | The audit committee's charter. |
| `priv/sandbox_exec.py`, `priv/codeact_runner.py`, `c_src/` | The code sandbox launcher and native helpers. |
| `crane` | The POSIX shell launcher: `setup`, `up`, `doctor`, `ask`, `chat`, `inbox`, `decide`, `status`, `logs`, `down`, `rescue`, `provider`, `validate`, `export`, `build`. |
| `tools/crane_cli/` | The install layer, in Python (standard library and PyYAML): setup wizard, provider onboarding, exporter (`crane.yaml` → `runtime/`), gateway, doctor, client. |
| `compose.yaml` | The container topology: networks, ports, hardening. |
| `deploy/Containerfile`, `deploy/Containerfile.tools` | The application image and the tools/gateway image. |
| `tools/literal_gate.py` | The gate that keeps deployment literals out of the tree. |
| `tools/add_license_headers.py`, `tools/release_ready.py` | Licence headers; the release check. |
| `tools/crane_cli/tests/`, `tools/tests/` | Python tests of the install layer and of the release tools. |
| `deploy/Containerfile.test` | The test image: runs the published tests. |
| `test/` | Tests that ship (Elixir). |
| `docs/` | Design and reference documents. |

User state is created at setup and is never committed: `crane.yaml`, `secrets/`, `runtime/`.

## Invariants a change must keep

1. **The gate fails closed.** A tool call that the gate cannot decide is denied: unknown channel,
   unclassified tool, unavailable mandate registry, missing principal. Do not add a path that runs
   a tool without `Crane.ToolRunner` and `Crane.Mandate.Gate` (`lib/crane/tool_runner.ex`,
   `lib/crane/mandate/gate.ex`). Do not add a default that allows on error.
2. **Every tool declares its reach.** A new tool module implements `manifest/0` with the reach
   classes it needs (`lib/crane/permissions/reach.ex`). A tool without a manifest is denied on every
   gated channel. Declare the narrowest classes that are true; add locks for parameter values that
   widen the effect.
3. **No deployment literal in the tree.** No person's name, host path of a development machine,
   tracker number, incident date, session label or model identifier. The gate is
   `tools/literal_gate.py`. Run its self-test first: a green scan means nothing unless the planted
   control turns it red. The reason for a rule goes in `docs/`, not in a code comment.
4. **Models are chosen by role, never named in `lib/`.** Code asks for a role or tier; the
   install maps roles to models (`crane.yaml` → `runtime/config.json`, read by
   `lib/crane/config/overlay.ex`). No model identifier remains in `lib/`; do not add one.
5. **A mechanism that can cut or drop data must say so** in its module documentation and in
   `docs/`: compaction, replay windows, bounded buffers, files on a memory-backed filesystem.
6. **A new switch goes in the switch inventory.** Every mode-style switch (an environment variable
   or application-env key that turns a mechanism on, off or record-only) is listed with its
   allowed values, default and purpose in the switch inventory (`lib/crane/switches.ex`, rendered
   to `docs/SWITCHES.md` by `mix crane.switches.doc`; a test keeps the two equal), read in `config/runtime.exs` with an
   explicit error on an unknown value, and, if users should set it, exposed through the installer
   (`tools/crane_cli/config.py`, `tools/crane_cli/export.py`).
7. **Text keeps its origin.** Code that writes a need or a board item from a job, from another
   need, or from model output passes on the least trusted origin of its sources
   (`lib/crane/trace.ex`).
8. **Self-changes go through a door.** Do not add a path by which an actor changes a script, a
   soul, a role note or source code except through `Crane.Evolution.Ledger.propose/2`.

## Checks to run

From `CONTRIBUTING.md`:

```sh
python3 tools/literal_gate.py --self-test
python3 tools/literal_gate.py
python3 tools/add_license_headers.py --check
PYTHONPATH=tools python3 -m unittest discover -s tools/crane_cli/tests
python3 -m unittest discover -s tools/tests
podman build -f deploy/Containerfile.test -t crane-test . && podman run --rm crane-test
```

The last command builds the test image and runs the published Elixir tests in it, with no
database: tests tagged `:db` are excluded unless `CRANE_DB_TESTS=1` and `DATABASE_URL` are set (use
`docker` for Docker). A change to a switch also needs `mix crane.switches.doc` so that `docs/SWITCHES.md`
stays equal to the inventory.

New source files need the licence header that `tools/add_license_headers.py` writes.

## How to add things

### A tool

1. Write `lib/crane/tools/<name>.ex` implementing `@behaviour Crane.Tool`: `describe/0`,
   `execute/1`, and `manifest/0` returning `Crane.Tool.Manifest.new(reach: [...], ...)`.
2. Add a tool actor: `priv/actors/<name>/soul.md` with front matter `id`, `type: tool`,
   `agency_level: 0`, `status: active`, `module: Crane.Tools.<Name>`, and a short body that says
   what the tool does. Copy `priv/actors/echo/soul.md` as a template.
3. Check which channels may now use it: `Crane.Permissions.allowed_tools/1` derives this from the
   tool's tier and each channel's ceiling (`lib/crane/permissions/channel_policy.ex`). If the tool
   must be denied on a channel its tier allows, add it to that channel's `omits` with a reason.
4. Add a test under `test/`.

### An actor document

1. Write `priv/actors/<id>/soul.md`: front matter (`id`, `type`, `role`, `capabilities`, `tags`,
   `neighborhood`, `agency_level`, `status`) and a body of instructions written for the model.
2. On an existing install, a new actor directory is copied to `/data/actors/` at the next boot. A
   changed baked soul of an existing actor is staged as an upstream candidate and is not adopted
   automatically unless it is a tool actor (`lib/crane/soul_upstream.ex`,
   `docs/ARCHITECTURE.md`, section 5.3).
3. An actor with `agency_level` 1 or more can be woken to vote and can propose self-changes. Give
   agency deliberately.

### A provider

Providers are configuration, not code. Add the provider and its priced models to `crane.yaml`
(`./crane setup` does this interactively), map roles to models, and run `./crane up`. A provider
speaks one of the two supported wire formats. See `docs/PROVIDERS.md` and
`config/crane.example.yaml`. A new wire format is code: the request encoder in `lib/crane/vendor/`
and the gateway's key injection in `tools/crane_cli/gateway.py`.

### A channel

1. Write an adapter that turns an incoming message into a call to
   `Crane.Channels.Intake.process/2` (`lib/crane/channels/intake.ex`) and delivers the reply.
   Copy the engineer endpoint (`lib/crane/channels/engineer_endpoint.ex`).
2. Authenticate the sender in the adapter (`lib/crane/sender_allowlist.ex`), failing closed when
   no sender is configured.
3. Add a profile for the channel in `lib/crane/permissions/channel_policy.ex`. A channel with no
   profile is zero-trust and can use no gated tool.
4. Decide the channel's origin for needs in `lib/crane/trace.ex` (`channel_origin/1`). A channel
   that carries text from outside the install is `external`.
5. Put it behind an off-by-default switch and add the switch to the inventory.

## What not to do

- Do not weaken the gateway: no token-free route other than `/health`, no forwarding of
  client-supplied principal headers, no route to hosts that are not configured providers.
- Do not publish the application's port or the gateway's internal ports, and do not publish the
  gateway's door on anything but loopback.
- Do not add network access to the application container, and do not attach other containers to
  `crane-internal`.
- Do not put secrets in `crane.yaml`. Secrets live in `secrets/` and reach containers as mounted
  files or through `runtime/crane.env`.
- Do not describe a reason with a story about a past incident. State the failure class the rule
  prevents.
- Do not turn on a shipped-but-off mechanism by default. Change `docs/COMPONENTS.md` and the
  presets in `tools/crane_cli/` together, with the evidence.

## Licence, credits and citation

The code is licensed AGPL-3.0-only, with additional attribution terms under section 7 in
`NOTICE`. The documentation is licensed CC-BY-SA-4.0. Keep the copyright notices, the licence
notices and the attribution line in every file that carries them, and in the credits that an
interactive user interface of a modified version displays. Mark a modified version as modified.

If you use crane in work you publish, please cite it as described in `CITATION.cff`. This is a
request, not a licence condition.
