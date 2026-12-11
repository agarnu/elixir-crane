# Installing crane

This guide takes you from a fresh checkout to a running install, and covers what each
generated file is, what the container layout guarantees, upgrades, backups, removal
and troubleshooting.

## Prerequisites

- Linux, with a container runtime and compose:
  - **Podman** 4.x or later, with `podman compose` (needs a compose provider) or `podman-compose`, or
  - **Docker** with the compose plugin (`docker compose`) or `docker-compose`.
- A POSIX shell (`/bin/sh`).
- About 6 GB of free memory for the crane container (configurable, see below), and
  about 4 GB of disk for images.
- At least one model provider: an OpenAI-compatible server (a local one, or a hosted
  API), or the Anthropic API.

Only rootless Podman on Linux was used to verify this release, and the compose file was not run
as written there; Docker is supported by the same files but was not exercised
(`docs/LIMITATIONS.md`).

Nothing else is installed on the host. Every Python tool runs inside the small
**tools image**, which `./crane` builds the first time you use it.

If both Podman and Docker are installed, `./crane` uses Podman. Set
`CRANE_RUNTIME=docker` to choose Docker.

## The five commands

```sh
git clone <repository-url> elixir-crane && cd elixir-crane
./crane setup          # interactive wizard: writes crane.yaml and secrets/
./crane up             # validate, export, build images, start, wait until healthy
./crane doctor         # verify providers, the door, the perimeter, the store
./crane ask "say hello in three languages"
```

Then, as needed:

| Command | What it does |
|---|---|
| `./crane chat` | Your conversation with crane, one message per line, on the `operator` channel (`--conversation ID`, default `console`); an empty line or Ctrl-D quits. |
| `./crane inbox [--json] [--ack]` | What waits on you: decisions, board items addressed to you, messages. `--ack` marks the messages shown as read. |
| `./crane decide <ref> assent\|dissent --reason "..."` | Records your decision on a sign-off or petition shown by `inbox`. |
| `./crane status` | Short summary: health, budget, self-evolution state. |
| `./crane logs [crane\|gateway\|postgres]` | Follow the logs. |
| `./crane down` | Stop the stack. Data volumes are kept. |
| `./crane rescue help` | Read-only troubleshooting inside the node. |
| `./crane provider ...` | Add, test or remove a provider. |
| `./crane validate` | Check `crane.yaml` without starting anything. |
| `./crane export` | Write `runtime/` from `crane.yaml` (`up` does this for you). |
| `./crane build` | Rebuild both images. |

`./crane ask` takes `--timeout SECONDS` (default 900), `--max-steps N` and `--json`.
It exits 0 on a result, 1 when the job ended in an error, 2 on timeout, 3 when it
could not reach crane or was refused.

## Day-to-day use: the operator's console

`ask`, `chat`, `inbox`, `decide` and `status` talk to the node as you, the operator, with the
token in `secrets/operator.token`. The node checks that token itself (it holds only its SHA-256).
The engineer's token is refused on these routes. A job started by `ask` or `chat` runs on the
`operator` channel: it may use ordinary tools, and a locked tool such as a shell command is not
closed for good but reachable through a petition that you decide.

A typical round:

1. `./crane ask "run the disk check and tell me the result"`. If the job needs a permission it
   does not have, it opens a petition and waits.
2. `./crane inbox` shows the petition with a ref, its reason and its tier, together with any
   other sign-off, board item or message waiting on you.
3. `./crane decide <ref> assent --reason "..."` (or `dissent`). Your reason is recorded with the
   decision. The parked job resumes when the petition passes. A second decision on the same ref
   is refused.
4. `./crane inbox --ack` marks the messages you have read.

What you are told arrives in two places: the lists `inbox` prints, and an outbox of messages
(at most 500 per principal; acknowledged ones are dropped oldest first, unacknowledged ones are
never dropped; a message is cut at 8,000 characters). Each list in `inbox` is cut at 200 entries
and says so. With no engineer configured, everything that used to be addressed to the engineer
goes to you. The routes behind these commands are in `docs/GOVERNANCE.md`, section 8.

The first `./crane up` builds the crane image, which downloads Elixir dependencies
and an embedding model of about 550 MB. The crane image is about 1.2 GB with the model and
about 0.7 GB without; the tools and gateway image is about 130 MB. The node reports healthy a
few seconds after it starts. Each reasoning step sends about 18,000 prompt tokens, because the
tool catalogue and the shared documents are in every step. To skip the model (crane then finds its
capabilities by keyword search only):

```sh
CRANE_BAKE_EMBEDDINGS=0 ./crane up
```

## Files in your checkout

| Path | Written by | Contents |
|---|---|---|
| `crane.yaml` | you, or `./crane setup` | The one file you edit. Part 1 (required): providers and roles. Part 2 (your choices): budget, autonomy, egress, sandbox, channels. |
| `secrets/` (mode 0700) | `setup` and `export` | One file per secret, mode 0600: `operator.token` (your API token; the gateway and the node hold only its SHA-256), `pg_password`, `release_cookie`, `gateway_internal.token` (the token the application presents to the gateway's provider routes and CONNECT proxy, so that other processes in the crane container cannot spend through your providers), `engineer.token` (only if enabled), and the provider key files you named in `crane.yaml`. |
| `runtime/config.json` | `export` | What the node reads at boot: providers (pointed at the gateway), resolved roles, prices, budget. Holds no secret. |
| `runtime/gateway.json` | `export` | What the gateway reads: sha256 of each accepted token and of the internal token, provider base URLs, key file locations, the egress allowlist, the daily call cap. |
| `runtime/crane.env` | `export` | The crane container's environment. Holds the database password, the release cookie, the internal gateway token and, if enabled, the bot token (mode 0600). Your operator and engineer tokens appear in it only as sha256 (with the MCP server enabled, the operator token is also written in plaintext for it). |
| `runtime/compose.env` | `export` | The host port of the door, read by `./crane`. |

`crane.yaml`, `secrets/` and `runtime/` are git-ignored and kept out of every image
build. Never edit `runtime/` by hand: change `crane.yaml` and run `./crane up` again.
Only the changed services are restarted.

## What runs, and what it guarantees

```
 host 127.0.0.1:4001 --> gateway --> crane:4001       inbound: bearer token checked at the gateway
                         gateway <-- crane            outbound: crane's only route out
                         gateway --> provider hosts   allowlist: your providers + egress.extra_domains
 postgres <-- crane                                   internal network only
```

Three containers, two networks:

- **crane-internal** (`internal: true`, no route out): postgres, crane, gateway.
- **crane-egress**: the gateway only.

**gateway** (the tools image running `python3 -m crane_cli gateway`) has three listeners:

- **The door, port 4001**, published on the host's `127.0.0.1` only. Every request
  must carry `Authorization: Bearer <token>`. Without a valid token the answer is 401
  and nothing is forwarded. The one exception is `GET /health`, which answers only
  `{"ok": true}` or `{"ok": false}`.
- **Provider routes, port 8787**, internal only, never published. `/p/<provider-id>/...`
  goes to that provider's `base_url`, with the provider key added by the gateway.
  crane never sees a key. Every request, and every CONNECT, must present the internal
  token (`secrets/gateway_internal.token`) as `Authorization: Bearer <token>` or
  `x-api-key: <token>`; without it the answer is 401, nothing is forwarded and
  nothing is counted. If the gateway has no internal token configured it answers 503
  instead. The token is never passed on to a provider, and any other key-like header
  crane sends is dropped. `GET /_gateway/stats` needs no token.
- **A CONNECT proxy, port 8788**, internal only, never published. It allows tunnels
  only to hosts in `egress.extra_domains`, on port 443, and only if they resolve to
  public addresses. With the default empty list it refuses everything.

**crane** runs as an unprivileged user on a read-only root filesystem, with all
capabilities dropped, `no-new-privileges`, a process limit and a memory limit. Its
data lives in the `crane-data` volume, mounted at `/data`.

**postgres** (`pgvector/pgvector:pg16`) has no published port, and is on the
internal network only.

What this layout guarantees:

- Nothing reaches crane except through the door, and the door needs a token.
- crane cannot open a connection to the internet itself. `./crane doctor` tests this
  from inside the crane container on every run.
- Provider keys stay in the gateway. A compromised crane process can spend through
  your providers, but it cannot read or copy the keys. Only the application's own
  process holds the internal token (its child processes get a scrubbed environment),
  so a command run by an agent job cannot call the provider routes.
- The gateway enforces `egress.gateway_calls_per_day` itself, as a second limit that
  does not depend on crane's own budget accounting. When the limit is reached it
  answers 429 until 00:00 UTC.

What it does not guarantee:

- It does not protect you from a provider. Whatever crane sends to a provider, the
  provider sees.
- The gateway's cap counts calls per UTC day, not cost. A few expensive calls stay
  under it. Use `budget` in `crane.yaml` to limit spending.
- The gateway keeps its counters in memory, so restarting it resets the day's count.
- A domain you add to `egress.extra_domains` is trusted for anything crane sends it.
- Anyone who can run commands as your user on the host can read `secrets/`.

## A model server on the host

The gateway, not crane, connects to providers. Containers reach the host as
`host.containers.internal` (Podman) or `host.docker.internal` (Docker); compose
defines both names for the gateway. The server on the host must listen on an address
the containers can reach. `127.0.0.1` is not enough; use `0.0.0.0` or the host's
bridge address, and firewall that port from your network if needed.

| Server | Start it with | `base_url` in crane.yaml |
|---|---|---|
| Ollama | `OLLAMA_HOST=0.0.0.0 ollama serve` | `http://host.containers.internal:11434/v1` |
| llama.cpp | `llama-server --host 0.0.0.0 --port 8080 -m <model.gguf>` | `http://host.containers.internal:8080/v1` |
| LM Studio | enable "Serve on local network" in the server settings | `http://host.containers.internal:1234/v1` |

With Docker, write `host.docker.internal` instead. A local server needs no key:
leave `key_file: null`. Give local models a price of `0`.

## Settings you may want to change

These environment variables are read by `./crane up`:

| Variable | Default | Meaning |
|---|---|---|
| `CRANE_MEMORY_LIMIT` | `6g` | Memory limit of the crane container. |
| `CRANE_PIDS_LIMIT` | `1024` | Process limit of the crane container. |
| `CRANE_TMP_SIZE` | `1g` | Size of crane's `/tmp` (in memory). |
| `CRANE_BAKE_EMBEDDINGS` | `1` | `0` builds the image without the embedding model. |
| `CRANE_UP_TIMEOUT` | `300` | Seconds `./crane up` waits for crane to be healthy. |
| `CRANE_PROJECT` | `crane` | The compose project name (volume and container names). |
| `CRANE_URL` | from `crane.yaml` | Base URL of the door for `ask`, `chat`, `status`, `doctor`. |

`ask`, `chat`, `status` and `doctor` use host networking to reach `127.0.0.1`. On a
platform where containers cannot share the host's network, set
`CRANE_URL=http://host.docker.internal:4001`.

## Upgrading

```sh
./crane down
git pull
./crane build
./crane up
./crane doctor
```

Data volumes survive the upgrade. Keys a new version adds to `crane.yaml` take their
defaults; `./crane validate` reports keys it no longer knows and values it no longer
accepts.

## Backing up

Four things make an install:

1. `crane.yaml`
2. `secrets/`
3. the `crane-data` volume (crane's files)
4. the `crane-pg` volume (the event store)

The `crane-data` volume is mounted at `/data`, the node's data root (`CRANE_DATA_ROOT`). Everything
the node keeps as files is under it: the board and initiatives (`/data/blackboard.json`,
`/data/initiatives.json`), pipelines and published scripts (`/data/governance/`), actor
documents, notebooks and bulletins (`/data/actors`), conversations and cut context
(`/data/context-history`), the audit log and the audit committee's store (`/data/audit`,
`/data/auditor`), capsules, the channel inbox, the operators' outboxes (`/data/outbox`) and the
event-log fallback buffer (`/data/eventlog_fallback.ndjson`). The full list is in
`docs/ARCHITECTURE.md`, section 4. `/tmp` in the container is memory-backed and is not a place
that survives a restart; the node does not count it as persistent, and `GET /health` reports
`persistence {ok, not_persistent, at_risk, unwritable, ...}`. Back up both volumes at the same time, with
the stack stopped.

With the stack stopped (`./crane down`), using Podman (replace `podman` with `docker`
for Docker):

```sh
tar czf crane-config.tgz crane.yaml secrets
podman volume export crane_crane-data > crane-data.tar
podman volume export crane_crane-pg  > crane-pg.tar
```

On Docker, which has no `volume export`:

```sh
docker run --rm -v crane_crane-data:/v -v "$PWD":/b debian:bookworm-slim tar cf /b/crane-data.tar -C /v .
docker run --rm -v crane_crane-pg:/v  -v "$PWD":/b debian:bookworm-slim tar cf /b/crane-pg.tar  -C /v .
```

The volume names are `<project>_crane-data` and `<project>_crane-pg`; list them with
`podman volume ls` or `docker volume ls`. Keep the backup of `secrets/` as private as
the directory itself.

## Uninstalling

```sh
./crane down -v                 # stop and delete the data volumes
podman rmi localhost/crane:local localhost/crane-tools:local   # or docker rmi
rm -rf crane.yaml secrets runtime
```

Then delete the checkout.

## Troubleshooting

Run `./crane doctor` first. It prints one line per check; the names below are the
check names it prints.

| Check | Result | Meaning and fix |
|---|---|---|
| `config` | FAIL | `crane.yaml` is missing or invalid. `./crane validate` lists every problem. |
| `secrets` | FAIL | A secret or key file is missing. `./crane export` creates the generated ones; key files come from `./crane provider`. |
| `secrets` | WARN | A secret is readable by other users. `chmod 700 secrets && chmod 600 secrets/*`. |
| `runtime-files` | WARN | `runtime/` is missing or older than `crane.yaml`. `./crane up` applies the change. |
| `images` | WARN | An image is not built yet. `./crane build`. |
| `stack` | WARN | The stack is not running; live checks were skipped. `./crane up`. |
| `gateway` | FAIL "nothing answers" | The gateway is not running or the port differs. `./crane logs gateway`; check `channels.http_port`. |
| `gateway` | FAIL "refuses everything" | `runtime/gateway.json` is invalid, so the gateway refuses all requests with 503. `./crane export`, then `./crane logs gateway`. |
| `gateway` | FAIL "full health document" | Something other than the gateway answers on the door's port. Only the gateway may be published. |
| `gateway` | WARN | The door answers but crane is not healthy yet. Wait for boot; `./crane logs crane`. |
| `gateway-token` | FAIL | A provider-route request without the internal token was not refused with 401. Run `./crane export`, then `./crane up`. |
| `providers` | FAIL | `secrets/gateway_internal.token` does not exist, or the probe inside the gateway could not read it (the message says which). Run `./crane export`, then `./crane up`. |
| `door-token` | FAIL | The gateway refuses `secrets/operator.token`. Run `./crane up` after changing a token. |
| `door-refuses` | FAIL | A request without a valid token got through. Check that `compose.yaml` publishes the gateway and not crane. |
| `crane-health` | WARN | crane reports degraded reasons. `./crane rescue check`. |
| `provider:<id>` | FAIL 401/403 | The provider refused the key. Check the key file with `./crane provider`. |
| `provider:<id>` | FAIL other | The gateway cannot reach the provider. Check `base_url`. A server on the host must listen on `0.0.0.0` and be addressed as `host.containers.internal`. |
| `provider:<id>` | WARN 429 | Rate limited by the provider, or the gateway's daily cap is reached (see `gateway-cap`). |
| `perimeter` | FAIL | The crane container can open connections to the internet directly. Check that crane is only on `crane-internal` in `compose.yaml`. |
| `perimeter` | WARN | The probe could not reach the gateway either, so the result says nothing. `./crane logs gateway`; run doctor again. |
| `store` | FAIL | crane cannot query its event store, or events were dropped while the database was unreachable. `./crane logs postgres`, then `./crane logs crane`. Note that crane's own `/health` keeps saying `ok` while the database is down; this check is the one that tells. |
| `store` | WARN | The database answers again, but events buffered during an outage have not all been written yet. Run doctor again in a minute. |
| `gateway-cap` | WARN | 90% or more of today's gateway calls are used. Raise `egress.gateway_calls_per_day` if this is expected. |
| `autonomy`, `budget` | PASS | For information: the preset and budget mode in force. |

Other problems:

| Symptom | Fix |
|---|---|
| `no container runtime found` | Install Podman or Docker. |
| `no compose found` | Install `podman-compose`, or the docker compose plugin. |
| Permission denied on `secrets/` inside a container, on Fedora/RHEL | SELinux: `./crane` adds the `z` label to its mounts when SELinux is present. Run it as the user who owns the checkout. |
| `ask` prints raw JSON instead of a sentence | The job finished but its result text was not found where the client looks. The JSON is the job's final event; `./crane logs crane` shows the rest. |
| `./crane up` times out waiting for health | The first boot can be slow. `./crane logs crane`, then `./crane doctor`. |
| `./crane up` times out and `./crane logs crane` shows that `postgres` or `gateway` cannot be resolved | The stack relies on name resolution between containers on an internal network. Some older runtime versions do not provide it there. Update the container runtime. |
