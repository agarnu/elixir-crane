# Connecting models

crane needs at least one model it can call. It can be a server on your own machine
(Ollama, llama.cpp, vLLM, LM Studio, LocalAI, Jan), a hosted provider with an API key
(OpenRouter, OpenAI, Mistral, Anthropic, ...), or several of each. `./crane setup` walks
you through it; this page explains what it does and how to do the same by hand.

Contents: [the two wires](#the-two-wires) · [presets](#presets) ·
[local servers](#running-a-local-server-so-crane-can-reach-it) · [roles](#roles) ·
[how roles are suggested](#how-roles-are-suggested) · [the capability floor](#the-capability-floor) ·
[other providers](#a-provider-the-presets-do-not-know) · [prices](#prices) ·
[the hints table](#the-hints-table) · [MCP](#mcp) · [commands](#commands)

## The two wires

Every provider in `crane.yaml` speaks one of two wire formats:

| wire | listing | chat call | key header |
|---|---|---|---|
| `openai` | `GET <base_url>/models` | `POST <base_url>/chat/completions` | `Authorization: Bearer <key>` |
| `anthropic` | `GET <base_url>/models` | `POST <base_url>/messages` | `x-api-key: <key>` plus `anthropic-version` |

`openai` covers every local server listed here and most hosted providers.
`anthropic` is Anthropic's native API. `base_url` always stops *before*
`/chat/completions` or `/messages`.

crane itself never holds a key. Its only route out is the **gateway** container, which
reads each key from its file under `secrets/` and adds the header on the way out. The
gateway lets crane reach only your providers' hosts (plus `egress.extra_domains`, empty
by default).

## Presets

A preset is a template: setup shows its base URL and lets you change it. Nothing is
pre-selected. `./crane provider list-presets` prints the same list.

| preset | base URL | key | what its model listing tells the wizard |
|---|---|---|---|
| `ollama` | `http://host.containers.internal:11434/v1` | no | ids; native `/api/tags` and `/api/show` add parameter size, capabilities (completion, vision, tools, embedding) and the configured context |
| `llamacpp` | `http://host.containers.internal:8080/v1` | optional | one model; `meta` gives trained context and parameter count, `/props` the allocated context and vision |
| `vllm` | `http://host.containers.internal:8000/v1` | optional | ids and `max_model_len` |
| `lmstudio` | `http://host.containers.internal:1234/v1` | no | ids; native `/api/v0/models` adds type (llm, vlm, embeddings) and context |
| `localai` | `http://host.containers.internal:8080/v1` | optional | ids |
| `jan` | `http://host.containers.internal:1337/v1` | optional | ids |
| `openrouter` | `https://openrouter.ai/api/v1` | yes | the richest: price, context, image input, supported parameters, for every model |
| `openai` | `https://api.openai.com/v1` | yes | ids only |
| `mistral` (EU) | `https://api.mistral.ai/v1` | yes | context and capabilities (chat, vision, function calling); no prices |
| `groq` | `https://api.groq.com/openai/v1` | yes | context window; no prices |
| `together` | `https://api.together.xyz/v1` | yes | type, context, price per million tokens |
| `fireworks` | `https://api.fireworks.ai/inference/v1` | yes | ids only |
| `deepinfra` | `https://api.deepinfra.com/v1/openai` | yes | price, context, tags (asked with `?filter=with_meta`) |
| `gemini` | `https://generativelanguage.googleapis.com/v1beta/openai` | yes | ids only (Google labels this compatibility endpoint beta) |
| `xai` | `https://api.x.ai/v1` | yes | ids; its `/language-models` listing adds prices and input types |
| `deepseek` | `https://api.deepseek.com` | yes | ids only; prices differ by time of day |
| `cerebras` | `https://api.cerebras.ai/v1` | yes | ids only |
| `scaleway` (EU) | `https://api.scaleway.ai/v1` | yes | ids; the wizard was not tested against this provider's listing |
| `ovhcloud` (EU) | `https://oai.endpoints.kepler.ai.cloud.ovh.net/v1` | optional | ids; the wizard was not tested against this provider's listing; without a key the rate is a couple of requests a minute |
| `nebius` | `https://api.tokenfactory.nebius.com/v1` | yes | ids; the wizard was not tested against this provider's listing |
| `ionos` (EU) | `https://openai.inference.de-txl.ionos.com/v1` | yes | ids; the wizard was not tested against this provider's listing |
| `anthropic` | `https://api.anthropic.com/v1` | yes | context, image input, and a model *line* (haiku, sonnet, opus, ...) used as a tier signal; no prices |

"ids only" means the wizard has to get price, context and image support from the
hints table or from you.

## Running a local server so crane can reach it

crane, the gateway and the setup wizard run in containers. To them, "localhost" is the
container itself, not your machine. Two things are needed:

1. **The server listens beyond loopback** (on `0.0.0.0`). Most local servers listen on
   `127.0.0.1` by default, which a container cannot reach.
2. **The containers use the host's name for your machine.** With podman that is
   `host.containers.internal` (added automatically). With Docker Desktop it is
   `host.docker.internal`. The gateway container, which makes the real calls, is given
   both names by `compose.yaml` (`extra_hosts: host-gateway`), so either works in
   `crane.yaml` with either runtime. The wizard tries `host.containers.internal` first,
   then `host.docker.internal`, then lets you type a URL.

If the wizard cannot reach a local server that is running and listening on `0.0.0.0`,
choose "type model ids by hand". This can happen with Docker Engine on Linux, where the
wizard's own container may not know the host names. The gateway will still reach the
server; check it afterwards with `./crane doctor` and `./crane provider test`.

A host firewall may also block the container network from the server's port: allow it.

| server | how to start it for crane |
|---|---|
| Ollama | Set `OLLAMA_HOST=0.0.0.0` (Linux: a systemd drop-in for `ollama.service`; macOS: `launchctl setenv OLLAMA_HOST 0.0.0.0`, then restart the app; Windows: the "Expose Ollama to the network" setting). Also set `OLLAMA_CONTEXT_LENGTH=32768` or more: the default context is small, and crane's prompts are long, so a small context silently cuts them. The official `ollama/ollama` container image already listens on `0.0.0.0`. |
| llama.cpp `llama-server` | `llama-server -m model.gguf --host 0.0.0.0 --jinja -c 32768`. The default port is 8080. With `--api-key`, give the wizard the same key. Add `--mmproj` for image input. |
| vLLM | `vllm serve <model> --host 0.0.0.0 --max-model-len 32768` (and `--api-key` if you want one). |
| LM Studio | Developer tab: start the server, enable "Serve on Local Network", load the model with a context length of 32768 or more. |
| LocalAI | Listens on 8080; set an API key if you want one. |
| Jan | Settings > Local API Server: start it and set the host to `0.0.0.0`. |

## Roles

crane does not use one model for everything. Each role names one model as
`<provider-id>/<model-id>`:

| role | what it does | if left empty |
|---|---|---|
| `workhorse` | most reasoning steps. **Required.** | (none: crane will not start) |
| `stronger` | critical steps: file writes, code | the workhorse |
| `escalation` | used only when a job's mandate grants it | the stronger model |
| `small` | cheap background reads | the workhorse |
| `vision` | anything with an image in it | image input is refused, and crane says so |
| `audit` | the audit committee: seats that review crane's own changes, ideally from different vendors so their votes are independent | three seats of the stronger model |

How roles meet providers (`lib/crane/config/overlay.ex`):

- Each of `workhorse`, `stronger`, `escalation` and `small` names models on a single provider, but
  the four roles may use different providers. A stronger step, or an escalation, is sent on that
  role's own provider.
- `vision` and `audit` entries may mix providers.
- With no `vision` model, image input is refused with "no vision-capable model is configured".
- The audit committee seats an odd number of models, between 3 and 9. A list shorter than three
  repeats models, and every report says `diversity: degraded`. An even list drops its last seat.
  The seats are therefore not always three: the wizard suggests three families when it can.
- Crane refuses to call a model it cannot price. Prices come only from configuration.
- At most 32 providers; a model id has at most 200 characters.

## How roles are suggested

Nobody can rank models well from metadata alone. The wizard therefore *suggests*, shows
its reason and a runner-up for every role, and lets you change any of them. The rule
is vendor-neutral and works on whatever metadata exists.

1. **Candidates.** Only chat models. Embedding, rerank, audio, image-generation,
   moderation and OCR models are excluded. The provider's own listing decides this when
   it says (Mistral's `completion_chat`, Ollama's capabilities, OpenRouter's output
   modalities, Together's type); otherwise the model id decides (`embed`, `rerank`,
   `whisper`, `tts`, ...). A model without a price is never picked. It is listed as
   "needs a price" instead.
2. **Floor for a text role:** chat-capable, context of 16k tokens or more. An unknown
   context passes, with a warning to configure the server for at least 16k. A model
   that failed the live probe is excluded.
3. **Workhorse:** the cheapest model that clears the floor, comparing the blended price
   `(3 × input + output) / 4` (agent loops read far more than they write). A model whose
   probe passed comes before one not probed. Ties, which are common among free local
   models, are broken by: at least 8B parameters, then at least 32k context, then the
   name, then the smaller model (faster).
4. **Stronger:** the cheapest model that is *clearly* more capable than the workhorse.
   That means a higher tier (from the vendor's model line or the hints table), or a
   price at least 3 times the workhorse's, or, between free local models, at least 1.5
   times the parameters. A paid hosted model counts as stronger than a free local
   workhorse. If no model qualifies, the stronger role is the workhorse.
5. **Escalation:** the most capable model available. Paid models are ranked by list
   price (the best vendor-neutral proxy within a market), then tier, then parameter
   count, then name.
6. **Small:** the cheapest model with at least 8k context.
7. **Vision:** the workhorse if it accepts images; otherwise the cheapest model known to
   accept images (from the listing, the hints table, or the vision probe). None known:
   image input is refused.
8. **Audit:** the most capable model of each vendor family, three families if possible.
   The family is read from the model id (`claude` → anthropic, `gemini`/`gemma` →
   google, `llama` → meta, ...); if the id says nothing, the provider id stands in. A
   router such as OpenRouter serving two vendors' models counts as two families. With
   fewer than three families, seats repeat and the wizard says "degraded diversity".

**Where it guesses.** Each of these is marked in the reason it prints:

- *Price as a capability proxy.* A more expensive model is assumed to be more capable.
  This usually holds within one vendor's line-up and often fails across vendors.
- *Tiers from the hints table*: a dated, partly third-party snapshot (see below).
- *Model family, parameter count and model kind read from the id* (e.g. `70b`,
  `embed`). The table marks these with `*`.
- *Name words* (`mini`, `flash`, `haiku`, `small`, `lite`, `nano` versus `pro`, `opus`,
  `large`, `max`, `ultra`) are the last resort, used only when nothing else separates two
  models. The reason then says "guessed from the name".
- *Paid beats free.* A hosted paid model is assumed stronger than a free local one.

**With only one model** every text role gets it, and the wizard says what that costs.
There is no escalation headroom (a hard step cannot move to a stronger model), and the
audit committee is three seats of one model, so its votes are not independent.

## The capability floor

crane's reasoning loop does **not** use native tool calling. At every step it asks the
model for exactly one JSON object:

```json
{"thought": "<one sentence>", "tool": "<tool name>", "params": {"...": "..."}}
```

crane then parses it. It tolerates code fences and `<think>` blocks around the object.
What a model must do, therefore:

- follow a long system prompt (tool descriptions, role notes, history): **at least 16k
  tokens of context, 32k or more preferred**;
- return one well-formed JSON object with those three keys, step after step;
- report token usage in its responses, so spend can be metered.

The wizard's **live probe** (`./crane provider probe --chat <model>`, or "probe now" in
setup) checks exactly that with 2 or 3 tiny calls:

1. a plain completion that must return text and usage counts;
2. the JSON step, first without and then with `response_format: {"type": "json_object"}`.
   If the second works, `json_mode: true` is recorded. It is tried when the listing
   says the model supports it or says nothing, and skipped when the listing says no.

It also times the calls. A separate vision probe sends a small red square and checks
that the model names the colour.

**Small local models.** Public evidence is thin and mostly vendor-reported or from blog
round-ups, so treat it as a rough guide only:

- about 8–9B dense parameters at 4-bit is the smallest size generally reported as
  workable for single-agent tool loops;
- 3–4B models are usable for narrow, single-step tasks;
- below about 4B, multi-step use is unreliable;
- LM Studio's own documentation warns that structured output is poor under about 7B.

Run the probe. Then watch the first few jobs: a model that passes one probe can still
drift over a long loop.

## A provider the presets do not know

Any OpenAI-compatible endpoint works. In setup choose "other" and give the base URL.
That is the part before `/chat/completions`, usually ending in `/v1`. Or by hand:

```sh
./crane provider probe --base-url https://api.example.com/v1 --key-file ~/example.key
./crane provider add --id example --base-url https://api.example.com/v1 \
    --key-file ~/example.key --models model-a,model-b --price model-a=0.2/0.8 --price model-b=1/4
```

A provider whose API rejects the `max_tokens` request field (some hosted APIs require
`max_completion_tokens`) is configured in `crane.yaml` with `max_tokens_param: max_completion_tokens`
on that provider; the default is `max_tokens`.

`add` copies the key into `secrets/example.key` (mode 0600). After adding a provider,
re-run `./crane setup` to revisit the roles. The gateway allows the provider's host
automatically. If the endpoint needs no key, leave the key out.

If the endpoint is not OpenAI-compatible, crane cannot use it directly. Put an
OpenAI-compatible proxy in front of it (several open-source ones exist), and point crane
at the proxy.

## Prices

crane refuses to call a model it cannot price. Every call is checked against your
budget before it is made, and an unknown price would make the budget meaningless.
Prices are per million tokens, input and output, in USD or EUR.

Where the wizard gets them, in order:

1. **The provider's listing** (OpenRouter, Together, DeepInfra, xAI). Used as given.
2. **The hints table**, for providers whose listing carries no price (OpenAI, Mistral,
   Anthropic, Gemini, DeepSeek, Groq, Cerebras, ...). The value is shown pre-filled,
   with its source, grade and date, and you can change it. It is never applied silently.
3. **You.** For a model on your own machine, 0 is right. For anything else, take the
   price from the provider's price page.

Some providers charge more for very long prompts, or at peak hours (DeepSeek). Enter the
higher price: the budget then errs on the safe side.

## One endpoint by environment, without the installer

A node started without `runtime/config.json` (the file `CRANE_CONFIG_JSON` names) has no provider,
and model calls fail with "no provider configured". Without the installer, exactly one
OpenAI-compatible endpoint can be set by environment: `VENDOR_MODEL_API_URL` (the full
completions URL), `VENDOR_MODEL_API_KEY`, `VENDOR_MODEL_NAME`, and the prices
`VENDOR_MODEL_PRICE_INPUT_PER_MTOK`, `VENDOR_MODEL_PRICE_OUTPUT_PER_MTOK` and
`VENDOR_MODEL_PRICE_CURRENCY` (`USD` by default, or `EUR`). Without both prices the endpoint is
refused. In an install made with `./crane setup` this path is not used: the gateway holds the key.
Model identifiers are never named in the code under `lib/`, and the Anthropic wire is an
ordinary provider.

## The hints table

`tools/crane_cli/data/model-hints.json` is an optional, dated table. It only fills
metadata a provider's listing does not give (price, tier, context, image input, vendor
family) and breaks ties. Each entry has:

- `match`: a regular expression on the model id;
- `tier`: `small`, `workhorse`, `stronger` or `escalation`;
- prices, `context` and `vision`;
- `host` (when set, the price applies only on that API host: the same open-weight model
  costs different amounts at different hosts);
- `source`: a URL;
- `confidence`:
  - `official`: read from the vendor's own page;
  - `aggregator`: from a third-party price tracker, not confirmed;
  - `community`: blog-level, used for local models and carrying no price.

Hints age. The table carries an `as_of` month, and the wizard says when it is over 120
days old. Setup works with no hints at all (`./crane setup --no-hints`). Prices and tiers
then come only from your providers and from you.

To override or extend it, create `model-hints.local.json` beside `crane.yaml`, in the
same format:

```json
{"families": [
  {"match": "my-finetune-v\\d", "vendor_family": "acme", "tier": "workhorse",
   "input_per_mtok": 0, "output_per_mtok": 0, "context": 65536, "confidence": "community",
   "source": "https://example.com/my-notes"}
]}
```

An entry with the same `match` as a shipped one replaces it. New entries are tried
before every shipped entry.

## MCP

crane can act as an **MCP server**: it exposes its tools to MCP clients (for example a
coding assistant) behind the operator bearer token. This is off by default; turn it on
with `channels.mcp.enabled: true` or in setup.

crane **cannot yet consume tools from an external MCP server.** You cannot connect it to
another MCP server to give it new tools. Models are connected only through the two wires
above.

## Commands

```
./crane provider list-presets
./crane provider probe   --base-url URL [--wire openai|anthropic] [--key-file F] [--json]
                         [--chat MODEL] [--vision MODEL]
./crane provider suggest --base-url URL [--key-file F] [--price MODEL=IN/OUT[/CUR]] [--assume-free] [--json]
./crane provider add     --id ID (--preset NAME | --base-url URL [--wire W]) [--key-file F]
                         [--models a,b] [--price MODEL=IN/OUT[/CUR]] [--assume-free]
./crane provider remove  ID          # also clears roles that pointed at it
./crane provider test    [ID]        # listing plus a live probe of each role model
```

Never pass a key on the command line, where it could end up in shell history or the
process list. Use `--key-file`, or paste it into setup, where input is hidden.
