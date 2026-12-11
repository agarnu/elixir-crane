# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Write crane.yaml as the commented two-part file.

``dump(cfg)`` renders a config dict as YAML with a banner for PART 1 (REQUIRED) and
PART 2 (YOUR CHOICES) and an explanatory comment above every known key. Keys this
version does not know are kept, unchanged, after the known ones. Strings are plain
only when that is unambiguous; anything else (model ids with ':' and '/', URLs,
paths, words YAML reads as booleans) is double-quoted with escapes, so
``yaml.safe_load(dump(cfg)) == cfg``.

``config/crane.example.yaml`` is ``dump(example_config())``; regenerate it with
``python3 -m crane_cli.yaml_out --write-example`` (a test fails if it drifts).
"""
from __future__ import annotations

import math
import os
import re
import sys
import textwrap
from typing import Any, Dict, List, Optional

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
EXAMPLE_PATH = os.path.join(REPO_ROOT, "config", "crane.example.yaml")

PART1_KEYS = ["providers", "roles"]
PART2_KEYS = ["budget", "autonomy", "egress", "sandbox", "channels", "memory", "identity"]
TOP_ORDER = ["version"] + PART1_KEYS + PART2_KEYS

ORDER = {
    "providers.*": ["id", "wire", "base_url", "key_file", "max_tokens_param", "models"],
    "providers.*.models.*": ["id", "input_per_mtok", "output_per_mtok", "currency", "context", "vision", "json_mode"],
    "roles": ["workhorse", "stronger", "escalation", "small", "vision", "audit"],
    "budget": ["mode", "monthly_usd", "hourly_burn_usd", "calls_per_2h"],
    "autonomy": ["preset", "overrides"],
    "egress": ["extra_domains", "gateway_calls_per_day"],
    "sandbox": ["code_act", "require_fence"],
    "channels": ["http_port", "engineer", "mcp", "telegram"],
    "channels.telegram": ["enabled", "token_file", "operator_ids"],
    "memory": ["lessons"],
    "identity": ["name", "concierge_name"],
}

COMMENTS = {
    "version": "Format version of this file.",
    "providers": "Where models are served. Add more with './crane setup' or './crane provider add'. "
                 "Keys never appear here: each provider names a key file under secrets/.",
    "providers.*.id": "Your label for this provider: lowercase letters, digits, '_' (up to 31 "
                      "characters), starting with a letter. 'gateway' and 'default' are reserved.",
    "providers.*.wire": "openai (any OpenAI-compatible server, local or hosted) | anthropic (Anthropic's native API).",
    "providers.*.base_url": "API base URL WITHOUT /chat/completions or /messages. A server on this machine is "
                            "host.containers.internal (podman) or host.docker.internal (docker) as seen "
                            "from the containers.",
    "providers.*.key_file": "File holding the API key, e.g. secrets/openrouter.key (mode 0600). null for a "
                            "keyless local server. Only the gateway reads it; crane never sees a key.",
    "providers.*.models": "The models crane may call on this provider. Every model needs a price: crane "
                          "refuses to call a model it cannot price, because its budget could not be enforced.",
    "providers.*.models.*.id": "The model id exactly as the provider lists it.",
    "providers.*.models.*.input_per_mtok": "Price per million input tokens (0 for a local model).",
    "providers.*.models.*.output_per_mtok": "Price per million output tokens (0 for a local model).",
    "providers.*.models.*.currency": "USD | EUR",
    "providers.*.models.*.context": "Optional: context window in tokens, as the server is configured.",
    "providers.*.models.*.vision": "Optional: true if the model accepts image input.",
    "providers.*.models.*.json_mode": "Optional: true if the model honours response_format {\"type\": \"json_object\"}.",
    "roles": "Which model does what, as \"<provider-id>/<model-id>\" (split on the first '/').",
    "roles.workhorse": "REQUIRED. Most reasoning steps; pick the cheapest model that reliably answers "
                       "with one JSON object per step.",
    "roles.stronger": "Critical steps (file writes, code). null: the workhorse.",
    "roles.escalation": "Used only when a mandate grants it. null: the stronger model.",
    "roles.small": "Cheap background reads. null: the workhorse.",
    "roles.vision": "Image input; the model must have vision: true. null: image input is refused, and crane says so.",
    "roles.audit": "Audit-committee seats, ideally 3 models from different vendors so their votes are "
                   "independent. []: three seats of the stronger model.",
    "budget": "Spending limits, in USD (EUR prices are compared as given).",
    "budget.mode": "enforce: a cap refuses further calls | alert: caps only warn | observe: spend is only "
                   "recorded. Trade: enforce can stop a job mid-way when money runs out; alert and observe "
                   "never stop anything, so a runaway loop costs real money.",
    "budget.monthly_usd": "Monthly budget; crane derives weekly and daily envelopes from it.",
    "budget.hourly_burn_usd": "Above this spend rate, scheduled (non-interactive) work is held; your own "
                              "requests still run.",
    "budget.calls_per_2h": "Circuit breaker on the number of model calls across all providers in any 2 hours.",
    "autonomy": "How much crane does on its own. See docs/CONFIGURATION.md for the full switch table.",
    "autonomy.preset": "observe: records what it would change about itself and changes nothing | "
                       "guided: answers its own open needs (helper scripts after a peer vote, role notes, "
                       "investigating its failures twice a day); self-edits of souls, forms, experiments "
                       "and code stay record-only | full: also enacts soul edits, forms and experiments. "
                       "Trade: more autonomy means more background spend (bounded by the budget) and "
                       "more change you did not ask for.",
    "autonomy.overrides": "Set single switches over the preset, e.g. {CRANE_EVOLUTION_MODE: observe}. "
                          "Only names from the table in docs/CONFIGURATION.md are accepted.",
    "egress": "What may leave this machine. The gateway is crane's only route out.",
    "egress.extra_domains": "Hosts reachable beyond your providers (exact host, or .suffix for a domain). "
                            "Trade: each entry is a place crane's tools could send data. Default: none.",
    "egress.gateway_calls_per_day": "Independent hard cap at the gateway on provider calls per UTC day; it "
                                    "does not trust crane's own ledger.",
    "sandbox": "Running model-written code.",
    "sandbox.code_act": "Let builder actors run model-written Python inside a kernel fence with no network. "
                        "Trade: off removes a capability (data work, quick computations); on runs code "
                        "you did not read, inside the fence.",
    "sandbox.require_fence": "Refuse to run code when the kernel cannot fence it (Landlock). false runs it "
                             "unfenced and marks every result so. Keep true unless you understand the risk.",
    "channels": "How you reach crane.",
    "channels.http_port": "Port of the HTTP API, published on 127.0.0.1 only.",
    "channels.engineer": "A second bearer token for an external engineering agent. Trade: another "
                         "credential that can submit work.",
    "channels.mcp": "Expose crane's tools to MCP clients (bearer-gated). crane is an MCP server only; it "
                    "cannot use tools from other MCP servers yet.",
    "channels.telegram": "Experimental chat-bot channel. token_file: the bot token file; operator_ids: "
                         "the user ids allowed to talk to crane.",
    "memory": "What crane remembers between jobs.",
    "memory.lessons": "Extract a lesson after each job and show relevant ones later. Trade: about one "
                      "extra model call per job.",
    "identity": "Names used in replies and logs.",
    "identity.name": "Name of this install.",
    "identity.concierge_name": "Display name of the actor that talks to you.",
}

HEADER = """\
crane.yaml: the one file you edit. Written by './crane setup'; edit it by hand or re-run
setup (it keeps your values and any keys it does not know, but rewrites the comments).
'./crane up' turns it into the generated files under runtime/, which are never edited
by hand. Full reference: docs/CONFIGURATION.md and docs/PROVIDERS.md."""

BANNER1 = ("═══ PART 1 — REQUIRED ═══",
           "The system cannot work without these: where models are served and which model plays which role.")
BANNER2 = ("═══ PART 2 — YOUR CHOICES ═══",
           "Risk appetite and quality of life. Every key has a safe default; each comment says what it trades.")
BANNER3 = ("═══ OTHER KEYS ═══",
           "Not recognised by this version of setup; kept exactly as found. './crane doctor' reports them.")

_PLAIN = re.compile(r"^[A-Za-z_][A-Za-z0-9_.\-]*$")
_YAML_WORDS = {"y", "n", "yes", "no", "true", "false", "on", "off", "null", "nan", "inf"}
WIDTH = 92


def _quote(s: str) -> str:
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20 or 0x7F <= o <= 0x9F:
            out.append("\\x%02x" % o)
        elif o in (0x2028, 0x2029, 0xFEFF) or 0xD800 <= o <= 0xDFFF or o in (0xFFFE, 0xFFFF):
            out.append("\\u%04x" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def scalar(v: Any) -> str:
    """One YAML scalar that safe_load reads back as the same Python value."""
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, float):
        if math.isnan(v):
            return ".nan"
        if math.isinf(v):
            return ".inf" if v > 0 else "-.inf"
        r = repr(v)
        if "e" in r or "E" in r:
            mant, _, exp = r.lower().partition("e")
            if "." not in mant:
                mant += ".0"
            if exp[0] not in "+-":
                exp = "+" + exp
            r = f"{mant}e{exp}"
        elif "." not in r:
            r += ".0"
        return r
    if isinstance(v, str):
        if _PLAIN.match(v) and v.lower() not in _YAML_WORDS:
            return v
        return _quote(v)
    raise TypeError(f"cannot write a {type(v).__name__} to crane.yaml")


def _key(k: Any) -> str:
    return scalar(k)


def _comment(lines: List[str], text: Optional[str], level: int) -> None:
    if not text:
        return
    pad = "  " * level
    for ln in textwrap.wrap(text, width=max(40, WIDTH - len(pad) - 2), break_on_hyphens=False):
        lines.append(f"{pad}# {ln}")


def _is_scalar(v: Any) -> bool:
    return v is None or isinstance(v, (bool, int, float, str))


def _flow(v: Any) -> Optional[str]:
    """Flow rendering for empty containers and short scalar lists, else None."""
    if isinstance(v, dict) and not v:
        return "{}"
    if isinstance(v, list):
        if not v:
            return "[]"
        if all(_is_scalar(x) for x in v):
            s = "[" + ", ".join(scalar(x) for x in v) + "]"
            if len(s) <= 72:
                return s
    return None


def _ordered(d: Dict[Any, Any], path: str) -> List[Any]:
    known = ORDER.get(path, [])
    return [k for k in known if k in d] + [k for k in d if k not in known]


def _emit_map(d: Dict[Any, Any], level: int, path: str, lines: List[str], comments: bool = True) -> None:
    pad = "  " * level
    for k in _ordered(d, path):
        sub = f"{path}.{k}" if path else str(k)
        if comments:
            _comment(lines, COMMENTS.get(sub), level)
        _emit_value(_key(k), d[k], level, sub, lines, pad, comments)


def _emit_value(head: str, v: Any, level: int, path: str, lines: List[str], pad: str, comments: bool) -> None:
    if _is_scalar(v):
        lines.append(f"{pad}{head}: {scalar(v)}")
        return
    f = _flow(v)
    if f is not None:
        lines.append(f"{pad}{head}: {f}")
        return
    lines.append(f"{pad}{head}:")
    if isinstance(v, dict):
        _emit_map(v, level + 1, path, lines, comments)
    elif isinstance(v, list):
        _emit_seq(v, level + 1, path + ".*", lines, comments)
    else:
        raise TypeError(f"cannot write a {type(v).__name__} to crane.yaml")


def _emit_seq(items: List[Any], level: int, path: str, lines: List[str], comments: bool) -> None:
    pad = "  " * level
    for n, it in enumerate(items):
        if _is_scalar(it):
            lines.append(f"{pad}- {scalar(it)}")
            continue
        f = _flow(it)
        if f is not None:
            lines.append(f"{pad}- {f}")
            continue
        if isinstance(it, dict):
            # Field comments only on the first item: the rest have the same shape.
            sub: List[str] = []
            _emit_map(it, level + 1, path, sub, comments and n == 0)
            inner = "  " * (level + 1)
            for i, ln in enumerate(sub):
                if ln.startswith(inner + "#"):
                    sub[i] = pad + ln[len(inner):]
                    continue
                if ln.startswith(inner) and not ln[len(inner)].isspace():
                    sub[i] = pad + "- " + ln[len(inner):]
                    break
            lines.extend(sub)
        elif isinstance(it, list):
            sub = []
            _emit_seq(it, level + 1, path + ".*", sub, comments)
            first = sub[0]
            sub[0] = pad + "- " + first.lstrip()
            lines.extend(sub)
        else:
            raise TypeError(f"cannot write a {type(it).__name__} to crane.yaml")


def _banner(lines: List[str], b) -> None:
    lines.append("")
    lines.append("# " + b[0])
    for ln in textwrap.wrap(b[1], width=WIDTH - 2):
        lines.append("# " + ln)
    lines.append("")


def dump(cfg: Dict[str, Any], header: Optional[str] = HEADER) -> str:
    """Render cfg as the commented two-part crane.yaml."""
    if not isinstance(cfg, dict):
        raise TypeError("crane.yaml must be a mapping")
    lines: List[str] = []
    if header:
        for ln in header.splitlines():
            lines.append("# " + ln if ln else "#")
        lines.append("")
    if "version" in cfg:
        _comment(lines, COMMENTS["version"], 0)
        _emit_value("version", cfg["version"], 0, "version", lines, "", True)
    for keys, banner in ((PART1_KEYS, BANNER1), (PART2_KEYS, BANNER2)):
        present = [k for k in keys if k in cfg]
        if not present:
            continue
        _banner(lines, banner)
        for i, k in enumerate(present):
            if i:
                lines.append("")
            _comment(lines, COMMENTS.get(k), 0)
            _emit_value(_key(k), cfg[k], 0, k, lines, "", True)
    other = [k for k in cfg if k not in TOP_ORDER]
    if other:
        _banner(lines, BANNER3)
        for k in other:
            _emit_value(_key(k), cfg[k], 0, str(k), lines, "", False)
    return "\n".join(lines).rstrip() + "\n"


def write_atomic(path: str, text: str, mode: int = 0o644) -> None:
    """Write via a temp file in the same directory, then rename: an interrupted write
    never leaves a half-written file."""
    d = os.path.dirname(os.path.abspath(path)) or "."
    tmp = os.path.join(d, f".{os.path.basename(path)}.tmp-{os.getpid()}")
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(text)
            fh.flush()
            os.fsync(fh.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


# --------------------------------------------------------------------------------------
# The documented example: one local Ollama provider and one hosted provider
# --------------------------------------------------------------------------------------

EXAMPLE_HEADER = """\
Example crane.yaml: one local Ollama server and one hosted provider (Mistral).
This file is generated from the same writer './crane setup' uses; do not edit it by
hand (regenerate: python3 -m crane_cli.yaml_out --write-example). Copy it to crane.yaml
only if you prefer editing to the wizard. Hosted prices below are examples: check your
provider's price page. Reference: docs/CONFIGURATION.md and docs/PROVIDERS.md."""


def example_config() -> Dict[str, Any]:
    return {
        "version": 1,
        "providers": [
            {"id": "local", "wire": "openai", "base_url": "http://host.containers.internal:11434/v1",
             "key_file": None,
             "models": [{"id": "gpt-oss:20b", "input_per_mtok": 0, "output_per_mtok": 0, "currency": "USD",
                         "context": 32768, "vision": False, "json_mode": True}]},
            {"id": "mistral", "wire": "openai", "base_url": "https://api.mistral.ai/v1",
             "key_file": "secrets/mistral.key",
             "models": [
                 {"id": "mistral-small-latest", "input_per_mtok": 0.15, "output_per_mtok": 0.6,
                  "currency": "USD", "context": 256000, "vision": True, "json_mode": True},
                 {"id": "mistral-large-latest", "input_per_mtok": 0.5, "output_per_mtok": 1.5,
                  "currency": "USD", "context": 256000, "json_mode": True},
             ]},
        ],
        "roles": {
            "workhorse": "local/gpt-oss:20b",
            "stronger": "mistral/mistral-small-latest",
            "escalation": "mistral/mistral-large-latest",
            "small": None,
            "vision": "mistral/mistral-small-latest",
            "audit": ["mistral/mistral-large-latest", "local/gpt-oss:20b", "mistral/mistral-small-latest"],
        },
        "budget": {"mode": "enforce", "monthly_usd": 20, "hourly_burn_usd": 2, "calls_per_2h": 1500},
        "autonomy": {"preset": "guided", "overrides": {}},
        "egress": {"extra_domains": [], "gateway_calls_per_day": 5000},
        "sandbox": {"code_act": True, "require_fence": True},
        "channels": {"http_port": 4001, "engineer": {"enabled": False}, "mcp": {"enabled": False},
                     "telegram": {"enabled": False, "token_file": None, "operator_ids": []}},
        "memory": {"lessons": True},
        "identity": {"name": "crane", "concierge_name": "Concierge"},
    }


def example_text() -> str:
    return dump(example_config(), header=EXAMPLE_HEADER)


def write_example(path: str = EXAMPLE_PATH) -> None:
    write_atomic(path, example_text())


if __name__ == "__main__":
    if sys.argv[1:] == ["--write-example"]:
        write_example()
        print("wrote " + os.path.relpath(EXAMPLE_PATH))
    else:
        print("usage: python3 -m crane_cli.yaml_out --write-example")
        sys.exit(1)
