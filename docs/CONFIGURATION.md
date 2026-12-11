# Configuration reference: `crane.yaml`

`crane.yaml` is the one file you edit. `./crane setup` writes it; you can also edit it
by hand and re-run setup at any time. Setup keeps your values and any key it does not
know, but it rewrites the comments. `config/crane.example.yaml` is a complete, commented
example, produced by the same writer the wizard uses.

The file has two parts, separated by banner comments:

- **PART 1 — REQUIRED**: the system cannot work without these (models and roles).
- **PART 2 — YOUR CHOICES**: risk appetite and quality of life. Every key has a safe
  default, and the comment beside it says what it trades.

Check the file with `./crane validate`. `./crane up` refuses to start while it reports
problems.

Contents: [Part 1](#part-1--required) · [Part 2](#part-2--your-choices) ·
[autonomy switches](#autonomy-presets-and-switches) · [generated files](#generated-files) ·
[validation](#validation)

## Part 1 — required

### `version`

Format version. Always `1`.

### `providers`

A list. Each provider is one endpoint. See [PROVIDERS.md](PROVIDERS.md) for presets and
how to run local servers.

| key | default | meaning |
|---|---|---|
| `id` | (required) | Your label, used in role references. `^[a-z][a-z0-9_]{0,30}$`; `gateway` and `default` are reserved. |
| `wire` | (required) | `openai` (any OpenAI-compatible server) or `anthropic` (Anthropic's native API). |
| `base_url` | (required) | http(s) URL **without** `/chat/completions` or `/messages`. A server on your machine is `host.containers.internal` or `host.docker.internal` as seen from the containers. |
| `key_file` | `null` | A file directly under `secrets/` holding the API key, e.g. `secrets/openrouter.key`, mode 0600. `null` for a keyless local server. Only the gateway reads it. |
| `max_tokens_param` | `max_tokens` | `max_completion_tokens` for a provider whose API rejects `max_tokens`. Any other value is a validation error. |
| `models` | (required, at least one) | The models crane may call here. |

At most 32 providers are accepted, and a model id has at most 200 characters; the node refuses to
boot with a larger file.

Each entry of `models`:

| key | default | meaning |
|---|---|---|
| `id` | (required) | The model id exactly as the provider lists it. Ids may contain `:` and `/`; quote them. At most 200 characters. |
| `input_per_mtok` | (required) | Price per million input tokens, a number ≥ 0. Use 0 for a local model. |
| `output_per_mtok` | (required) | Price per million output tokens, a number ≥ 0. |
| `currency` | (required) | `USD` or `EUR`. |
| `context` | absent | Context window in tokens, as the server is configured. Used for advice only. |
| `vision` | absent (false) | `true` if the model accepts image input. Required for the `vision` role. |
| `json_mode` | absent (false) | `true` if the model honours `response_format: {"type": "json_object"}`. |

crane refuses to call a model it cannot price: every call is checked against the budget
before it is made.

### `roles`

Which model does what, as `"<provider-id>/<model-id>"`. The reference is split on the
**first** `/`, so `openrouter/meta-llama/some-model` means provider `openrouter`, model
`meta-llama/some-model`.

| key | default | meaning |
|---|---|---|
| `workhorse` | (required) | Ordinary reasoning steps. |
| `stronger` | `null` → workhorse | Critical steps (file writes, code). Sent on this role's own provider. |
| `escalation` | `null` → stronger | Used only under a granted escalation. Sent on this role's own provider. |
| `small` | `null` → workhorse | The watch seat and cheap background reads. |
| `vision` | `null` → image input refused | Anything with an image; the model needs `vision: true`. With no vision model the node refuses image input with "no vision-capable model is configured". |
| `audit` | `[]` → 3 × stronger | The audit committee's seats, ideally from different vendors so their votes are independent. |

The roles `workhorse`, `stronger`, `escalation` and `small` each name models on one provider, but
the four roles may use different providers. The `vision` and `audit` entries may mix providers.
The audit committee always seats an odd number of models, between 3 and 9: a shorter list repeats
models, and every report then says `diversity: degraded`; an even list drops its last seat.

How setup suggests these: [PROVIDERS.md, How roles are suggested](PROVIDERS.md#how-roles-are-suggested).

## Part 2 — your choices

### `budget`

| key | default | meaning | what you trade |
|---|---|---|---|
| `mode` | `enforce` | `enforce`: a cap refuses further calls. `alert`: caps only warn. `observe`: spend is only recorded. | `enforce` can stop a job part-way when money runs out. `alert` and `observe` never stop anything, so a runaway loop costs real money. |
| `monthly_usd` | `20` | Monthly budget. The weekly envelope is 35 % of the monthly one and the daily envelope is 30 % of the weekly one; the weekly window is the ISO week in UTC. Must be > 0. | Higher allows more background work and longer jobs. |
| `hourly_burn_usd` | `2` | The burn-rate line: above this spend over the last hour, metered model calls are refused until the rate falls (in `enforce` and `alert` modes). The line does not distinguish your own requests from background work. Must be > 0. | Lower catches a runaway sooner but can also stop your own requests on a busy hour. |
| `calls_per_2h` | `1500` | Circuit breaker: model calls across all providers in any 2-hour window. Must be > 0. | Lower is safer against loops; too low interrupts long jobs. |

Crane refuses to call any model it cannot price. Prices come only from this file. Local compute is
not priced unless the cost ledger's `local_gpu_second_micro_usd` application setting is set.

### `autonomy`

| key | default | meaning | what you trade |
|---|---|---|---|
| `preset` | `guided` | `observe`, `guided` or `full`. See [the table below](#autonomy-presets-and-switches). | More autonomy brings more background spend (bounded by the budget) and more change you did not ask for. |
| `overrides` | `{}` | Single switches set over the preset, e.g. `{CRANE_EVOLUTION_MODE: observe}`. Only names from the table are accepted; overrides win. | — |

In plain terms:

- **observe**: crane records what it would change about itself and changes nothing. It
  runs no background jobs beyond votes on your own requests.
- **guided** (default): crane answers its own open needs. It may publish a helper script
  after a peer vote, write itself role notes, close stale needs, and investigate its own
  failures in two short windows a day. Changes to actor documents (souls), forms,
  experiments and code stay record-only. Expect a small, steady background spend, bounded
  by your budget.
- **full**: as guided, and it also enacts soul edits (through the in-system arbiter),
  forms and actor-run experiments. Code changes still stay record-only in this version.

### `egress`

| key | default | meaning | what you trade |
|---|---|---|---|
| `extra_domains` | `[]` | Hosts reachable through the gateway beyond your providers: an exact host (`api.github.com`) or a whole domain (`.example.org`), port 443 only. | Each entry is a place crane's tools could send data. |
| `gateway_calls_per_day` | `5000` | A hard cap on provider calls per UTC day, enforced by the gateway independently of crane's own ledger. | Lower is a tighter second safety net; too low stops work late in the day. |

Your providers' hosts are always allowed; nothing else is.

### `sandbox`

| key | default | meaning | what you trade |
|---|---|---|---|
| `code_act` | `true` | Builder actors may run model-written Python inside a kernel fence with no network. | Off removes a capability (data work, quick computations). On runs code you did not read, inside the fence. |
| `require_fence` | `true` | Refuse to run code when the kernel cannot fence it (Landlock). `false` (`CRANE_SANDBOX_REQUIRE_FENCE=false`) lets `code_act` run unfenced and marks every result `fenced: false`; published scripts always need the fence. | Keep `true` unless you understand the risk; `GET /health` reports whether the fence is available (`sandbox.state`). |

### `channels`

| key | default | meaning | what you trade |
|---|---|---|---|
| `http_port` | `4001` | Port of the HTTP API, published on 127.0.0.1 only. | — |
| `engineer.enabled` | `false` | A second bearer token (`secrets/engineer.token`) for an external engineering agent that may submit work. | Another credential to guard. |
| `mcp.enabled` | `false` | Expose crane's tools to MCP clients, behind the operator token. crane is an MCP server only; it cannot use tools from other MCP servers. | Another way in, for whoever holds the operator token. |
| `telegram.enabled`, `telegram.token_file`, `telegram.operator_ids` | `false`, `null`, `[]` | Experimental chat-bot channel: the bot token file under `secrets/` and the user ids allowed to talk to crane. | Messages pass through a third-party service. |

### `memory`

| key | default | meaning | what you trade |
|---|---|---|---|
| `lessons` | `true` | After each job, extract a lesson and show relevant ones later (`CRANE_MEMORY_LESSONS`). `false` stops extraction and retrieval and costs no model call; lessons already stored stay. | About one extra model call per job. |

### `identity`

| key | default | meaning |
|---|---|---|
| `name` | `crane` | Name of this install, used in replies and logs. |
| `concierge_name` | `Concierge` | Display name of the actor that talks to you. |

## Autonomy presets and switches

The preset sets these switches in the crane container's environment. A switch the
preset leaves unset keeps the node's built-in default (next section).

| Switch (env var) | observe | guided | full | What it gates |
|---|---|---|---|---|
| `CRANE_EVOLUTION_MODE` | `observe` | `enact` | `enact` | whether a self-change that passed its door is carried out, or only recorded |
| `CRANE_EVOLUTION_DOORS_OBSERVE` | *(unset)* | `soul,form,experiment,code,spawn` | `code,spawn` | doors held to record-only while the mode is `enact` |
| `CRANE_TRACE_ACTIVATION_KINDS` | *(empty)* | `all` | `all` | whether an open need wakes an actor to answer it |
| `CRANE_TRACE_TRIAGE_ANIMATION` | `observe` | `enact` | `enact` | whether a capability gap launches a triage job |
| `CRANE_TRACE_ENACT_SEARCH_TIERS` | `false` | `true` | `true` | whether a need may wake an actor found by search (not only one that declared interest) |
| `CRANE_GAP_NOTICE_MODE` | `observe` | `enact` | `enact` | whether a detected gap becomes a need |
| `CRANE_AUDIT_FOLLOWUP_MODE` | `observe` | `enact` | `enact` | whether audit recommendations become needs |
| `CRANE_SPAWN_TRIAGE_MODE` | `observe` | `enact` | `enact` | whether capability gaps are triaged by the triage actor |
| `CRANE_CURIOSITY_MODE` | `observe` | `active` | `active` | the self-investigation loop (`active`, `observe`, `off`; bounded: two windows a day) |
| `CRANE_AUDITOR_SCHEDULE` | `on` | `on` | `on` | the audit committee's own daily docket review and weekly review (`off` stops only these self-scheduled reviews; an audit the operator calls, and an emergency audit, still open) |
| `CRANE_ORCHESTRATOR_WATCH_MODE` | `off` | `off` | `observe` | the periodic watch seat (`off`, `observe`; records what it would do; no lever) |
| `CRANE_CODE_JUDGE_MODE` | `off` | `off` | `observe` | judge job per filed code proposal |
| `CRANE_WAKE_MODE` | `enact` | `enact` | `enact` | waking an idle actor to cast its vote |
| `CRANE_REQUEST_HISTORY_MODE` | `off` | `off` | `off` | "how this went before" note (measured: no effect) |

The sandbox and lessons switches (`CRANE_SANDBOX_REQUIRE_FENCE`, `CRANE_MEMORY_LESSONS`) come
from `sandbox.require_fence` and `memory.lessons`, not from the preset.

### The switch inventory

Every mode-style switch (about 120) is listed in one inventory, `lib/crane/switches.ex`: its
environment variable, application key, allowed values, default, the value in force, what it gates
and its class. A running node serves it at `GET /switches`. `docs/SWITCHES.md` is generated from
the same table (`mix crane.switches.doc`; do not edit it by hand) and a test keeps the two equal.
An unknown value for a switch stops the boot with an error that names the allowed values.

### What a node does with no configuration

A node started without the installer's environment (for example, in a test or by hand) changes
nothing about itself:

- Evolution, need activation, triage animation, gap notices, audit follow-ups, spawn triage and
  denial recurrence only record what they would do.
- The curiosity loop observes. The code judge, the orchestrator watch and the request-history note
  are off.
- The cost ledger enforces hard caps (`CRANE_COST_LEDGER_MODE=enforce`).
- Trusted origins are the loopback range only (`CRANE_TRUSTED_ORIGIN_CIDRS`).
- No provider is configured: model calls fail with "no provider configured".
- There is no default database credential: without `DATABASE_URL` the node runs with no store.
- No crash dump is written (`ERL_CRASH_DUMP_BYTES=0`).
- State lives under `CRANE_DATA_ROOT` (default `/data`; paths in `docs/ARCHITECTURE.md`,
  section 4).

The installer's autonomy preset turns mechanisms on explicitly.

### One endpoint without the installer

The node reads the installer's file when `CRANE_CONFIG_JSON` names one (`runtime/config.json`).
A file that is missing, unreadable, not JSON, of an unknown version or invalid stops the boot, with
every problem listed. Without any file, one OpenAI-compatible endpoint can be set by environment
only:

| Variable | Meaning |
|---|---|
| `VENDOR_MODEL_API_URL` | The full completions URL. |
| `VENDOR_MODEL_API_KEY` | The key. |
| `VENDOR_MODEL_NAME` | The model id. |
| `VENDOR_MODEL_PRICE_INPUT_PER_MTOK`, `VENDOR_MODEL_PRICE_OUTPUT_PER_MTOK` | Required: without both prices the endpoint is refused. |
| `VENDOR_MODEL_PRICE_CURRENCY` | `USD` (default) or `EUR`. |

### Changing one switch

Keep the preset and override the one switch under `autonomy.overrides`:

```yaml
autonomy:
  preset: guided
  overrides:
    CRANE_CURIOSITY_MODE: observe     # no self-investigation windows
    CRANE_EVOLUTION_DOORS_OBSERVE: "soul,form,experiment,code,spawn"
```

Overrides are applied after the preset, so they win. Then run `./crane up` again: the
switches reach the node through the generated environment file.

## Generated files

`./crane up` runs `export`, which turns `crane.yaml` into files under `runtime/`. **Do
not edit them by hand:** they are rewritten on every `up`. Change `crane.yaml` instead.

| file | read by | holds |
|---|---|---|
| `runtime/config.json` | the crane node at boot (`CRANE_CONFIG_JSON`; `lib/crane/config/overlay.ex`) | providers (routed through the gateway; each provider's credential is the internal gateway token), roles with fallbacks resolved, budget, identity. Holds no secret. |
| `runtime/gateway.json` | the gateway | inbound token hashes, the internal token's hash, provider upstreams and key file paths, extra domains, the daily call cap |
| `runtime/crane.env` | the crane container's environment | database URL, the operator's and engineer's tokens as SHA-256 hashes, the internal gateway token, budget breaker, sandbox and memory switches, autonomy switches (mode 0600) |

Secrets live in `secrets/` (directory mode 0700, files 0600). Setup creates these if they
are missing: `operator.token` (your bearer token for the HTTP API and the CLI),
`gateway_internal.token` (the token only the node presents to the gateway's provider routes),
`pg_password`, `release_cookie`, and `engineer.token` when the engineer channel is
enabled. Provider keys are `secrets/<provider-id>.key`. `crane.yaml`, `secrets/` and
`runtime/` are not committed to git.

## Validation

`./crane validate` (also run by `./crane up`) reports, in plain language:

- no provider;
- a malformed or duplicate provider id;
- an unknown `wire`;
- a `base_url` that is not http(s) or ends in `/chat/completions`;
- a model without a price or currency;
- a role naming a provider/model that does not exist;
- no `roles.workhorse`;
- a `vision` role model without `vision: true`;
- a missing key file;
- a budget number that is not greater than 0;
- an unknown autonomy preset or override name;
- **unknown keys**.

Unknown keys are reported, not ignored: a typo would otherwise silently fall back to a
default. Setup keeps unknown keys when it rewrites the file, so you can fix them yourself.
