# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Model endpoints: presets, model listings, live probes and role suggestions.

Stdlib only (urllib). Nothing here is a default: a preset is a template the user
confirms. Every listing parser is a small pure function over decoded JSON so it can
be tested with fixtures; network access lives in ``_request`` and the functions
that call it.

Two wires exist, matching what the node and the gateway speak:

* ``openai``    -- any OpenAI-compatible server: ``GET <base>/models``,
                   ``POST <base>/chat/completions``, ``Authorization: Bearer <key>``.
* ``anthropic`` -- Anthropic's native API: ``GET <base>/models``,
                   ``POST <base>/messages``, ``x-api-key`` + ``anthropic-version``.

``base_url`` never ends in ``/chat/completions`` or ``/messages``.

Key handling: a key is read from a file, passed only in request headers, and
removed from every message this module produces (``redact``). It is never printed.
"""
from __future__ import annotations

import argparse
import base64
import ipaddress
import json
import os
import re
import socket
import ssl
import struct
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import zlib
from dataclasses import asdict, dataclass, field
from decimal import Decimal, InvalidOperation
from typing import Any, Callable, Dict, Iterable, List, Optional, Tuple

try:
    from crane_cli import hints as _hints
except ImportError:  # running from inside the package directory
    import hints as _hints  # type: ignore

WIRES = ("openai", "anthropic")
ANTHROPIC_VERSION = "2023-06-01"
USER_AGENT = "crane-setup/1"

# --------------------------------------------------------------------------------------
# Presets (templates, never defaults)
# --------------------------------------------------------------------------------------

_HOST_NOTE = ("The wizard runs in a container: 'host.containers.internal' is your machine "
              "as seen from it (podman). With docker, use 'host.docker.internal' (on Linux "
              "the launcher adds it). The server must listen on 0.0.0.0, not only 127.0.0.1.")


def _preset(name, label, wire, base_url, needs_key, key_url_hint, notes, local=False, extra_hosts=()):
    host = urllib.parse.urlsplit(base_url).hostname
    return {"name": name, "label": label, "wire": wire, "base_url": base_url,
            "needs_key": needs_key, "key_url_hint": key_url_hint,
            "egress_host": None if local else host,
            "extra_egress_hosts": list(extra_hosts),
            "local": local, "notes": notes}


PRESETS: List[Dict[str, Any]] = [
    # ---- local servers ----
    _preset("ollama", "Ollama", "openai", "http://host.containers.internal:11434/v1", False, None,
            "On the host, make Ollama listen beyond loopback: OLLAMA_HOST=0.0.0.0 (Linux: a "
            "systemd drop-in for ollama.service; macOS: launchctl setenv OLLAMA_HOST 0.0.0.0; "
            "Windows: the 'Expose Ollama to the network' setting). Also raise the context: "
            "OLLAMA_CONTEXT_LENGTH=32768 or more, because the default is small and crane's "
            "prompts are long. " + _HOST_NOTE, local=True),
    _preset("llamacpp", "llama.cpp llama-server", "openai", "http://host.containers.internal:8080/v1", False, None,
            "Start it with --host 0.0.0.0 --jinja -c 32768 (or more). The default port is 8080. "
            "If you set --api-key, give "
            "the wizard the same key. It serves exactly one model. " + _HOST_NOTE, local=True),
    _preset("vllm", "vLLM", "openai", "http://host.containers.internal:8000/v1", False, None,
            "Start with --host 0.0.0.0 and a --max-model-len of 32768 or more. --api-key is "
            "optional; if set, give the wizard the same key. " + _HOST_NOTE, local=True),
    _preset("lmstudio", "LM Studio", "openai", "http://host.containers.internal:1234/v1", False, None,
            "In the Developer tab, start the server and enable 'Serve on Local Network'. Load "
            "the model with a context length of 32768 or more. " + _HOST_NOTE, local=True),
    _preset("localai", "LocalAI", "openai", "http://host.containers.internal:8080/v1", False, None,
            "Listens on 8080 by default; API keys are optional. " + _HOST_NOTE, local=True),
    _preset("jan", "Jan", "openai", "http://host.containers.internal:1337/v1", False, None,
            "Start Settings > Local API Server and set its host to 0.0.0.0. " + _HOST_NOTE, local=True),
    # ---- hosted, OpenAI-compatible ----
    _preset("openrouter", "OpenRouter", "openai", "https://openrouter.ai/api/v1", True,
            "openrouter.ai, Keys page",
            "One key, models from many vendors. Its listing gives price, context, image input "
            "and supported parameters for every model, so little is guessed."),
    _preset("openai", "OpenAI", "openai", "https://api.openai.com/v1", True,
            "platform.openai.com, API keys page",
            "The listing gives ids only: price and context come from the hints table or from you."),
    _preset("mistral", "Mistral (EU)", "openai", "https://api.mistral.ai/v1", True,
            "console.mistral.ai, API keys page",
            "The listing gives context and capabilities (chat, vision, function calling) but no prices."),
    _preset("groq", "Groq", "openai", "https://api.groq.com/openai/v1", True,
            "console.groq.com, API keys page",
            "The listing gives the context window; no prices."),
    _preset("together", "Together AI", "openai", "https://api.together.xyz/v1", True,
            "api.together.ai, Settings > API keys",
            "The listing gives type, context and price per million tokens.",
            extra_hosts=("api.together.ai",)),
    _preset("fireworks", "Fireworks AI", "openai", "https://api.fireworks.ai/inference/v1", True,
            "fireworks.ai, Account > API keys",
            "The OpenAI-style listing gives ids only."),
    _preset("deepinfra", "DeepInfra", "openai", "https://api.deepinfra.com/v1/openai", True,
            "deepinfra.com, Dashboard > API keys",
            "The wizard asks the listing for metadata (price, context, tags)."),
    _preset("gemini", "Google Gemini (OpenAI-compatible endpoint)", "openai",
            "https://generativelanguage.googleapis.com/v1beta/openai", True,
            "aistudio.google.com, Get API key",
            "Google labels this compatibility endpoint beta. The listing gives ids only."),
    _preset("xai", "xAI", "openai", "https://api.x.ai/v1", True, "console.x.ai, API keys",
            "The wizard also reads xAI's language-model listing for prices and input types."),
    _preset("deepseek", "DeepSeek", "openai", "https://api.deepseek.com", True,
            "platform.deepseek.com, API keys page",
            "The listing gives ids only. Prices differ by time of day: enter the peak price."),
    _preset("cerebras", "Cerebras", "openai", "https://api.cerebras.ai/v1", True,
            "cloud.cerebras.ai, API keys",
            "The listing gives ids only."),
    _preset("scaleway", "Scaleway Generative APIs (EU)", "openai", "https://api.scaleway.ai/v1", True,
            "console.scaleway.com, IAM > API keys",
            "Some accounts use https://api.scaleway.ai/<project_id>/v1 instead."),
    _preset("ovhcloud", "OVHcloud AI Endpoints (EU)", "openai",
            "https://oai.endpoints.kepler.ai.cloud.ovh.net/v1", False,
            "OVHcloud control panel, AI Endpoints > API keys",
            "Works without a key at a very low rate (a couple of requests per minute); use a key."),
    _preset("nebius", "Nebius Token Factory", "openai", "https://api.tokenfactory.nebius.com/v1", True,
            "Nebius Token Factory console, API keys", "EU and US regions."),
    _preset("ionos", "IONOS AI Model Hub (EU)", "openai", "https://openai.inference.de-txl.ionos.com/v1", True,
            "IONOS Data Center Designer, Token Manager",
            "The key is an IONOS authentication token."),
    # ---- Anthropic native ----
    _preset("anthropic", "Anthropic", "anthropic", "https://api.anthropic.com/v1", True,
            "console.anthropic.com, API keys page",
            "Native wire. The listing gives context, image input and a model line "
            "(haiku, sonnet, opus, ...) used as a tier signal; prices come from the hints table."),
]


def preset(name: str) -> Optional[Dict[str, Any]]:
    for p in PRESETS:
        if p["name"] == name:
            return dict(p)
    return None


# --------------------------------------------------------------------------------------
# Data types
# --------------------------------------------------------------------------------------

@dataclass
class ModelInfo:
    """Normalised metadata for one model. ``None`` always means "unknown"."""
    id: str
    context: Optional[int] = None
    input_per_mtok: Optional[float] = None
    output_per_mtok: Optional[float] = None
    currency: Optional[str] = None
    vision: Optional[bool] = None
    tools: Optional[bool] = None
    json_mode: Optional[bool] = None
    embedding: Optional[bool] = None
    params_b: Optional[float] = None
    family_hint: Optional[str] = None
    source: str = "listing"
    # Beyond the core fields:
    provider: Optional[str] = None
    kind: Optional[str] = None          # chat | embedding | rerank | audio | image | moderation | ocr
    tier_hint: Optional[str] = None     # small | workhorse | stronger | escalation
    price_source: Optional[str] = None  # where the price came from, shown to the user
    suggest: bool = True                # False: never picked automatically (limited access, retired)
    probe: Optional[str] = None         # passed | failed | None (not run)
    local: bool = False
    guesses: List[str] = field(default_factory=list)  # fields guessed from the model's name
    notes: List[str] = field(default_factory=list)

    @property
    def ref(self) -> str:
        return f"{self.provider}/{self.id}" if self.provider else self.id

    @property
    def priced(self) -> bool:
        return self.input_per_mtok is not None and self.output_per_mtok is not None

    @property
    def blended(self) -> Optional[float]:
        """(3 x input + output) / 4: agent loops read far more than they write."""
        if not self.priced:
            return None
        return (3 * self.input_per_mtok + self.output_per_mtok) / 4


@dataclass
class ProbeResult:
    ok: bool
    model: str
    chat_ok: bool = False
    usage_ok: bool = False
    json_ok: bool = False
    json_strict: bool = False
    json_mode: Optional[bool] = None
    vision_ok: Optional[bool] = None
    latency_ms: Optional[int] = None
    error_kind: Optional[str] = None
    error: Optional[str] = None
    detail: List[str] = field(default_factory=list)


class ProviderError(Exception):
    """A failure talking to an endpoint, classified for a human.

    kind: auth | not_found | unreachable | tls | rate_limited | bad_response
    """

    def __init__(self, kind: str, message: str, status: Optional[int] = None):
        super().__init__(message)
        self.kind = kind
        self.status = status

    def __str__(self):
        return f"{self.kind}: {self.args[0]}"


# --------------------------------------------------------------------------------------
# Key handling
# --------------------------------------------------------------------------------------

def read_key(key_file: Optional[str]) -> Optional[str]:
    """The key in ``key_file`` (first non-empty line, stripped), or None."""
    if not key_file:
        return None
    with open(key_file, encoding="utf-8") as fh:
        for line in fh:
            line = line.strip()
            if line:
                return line
    return None


def redact(text: str, key: Optional[str]) -> str:
    """Remove a key from text. If any 8-character piece of the key appears (a server
    echoing part of it), the whole text is replaced: better no detail than a leak."""
    if not text or not key:
        return text
    text = text.replace(key, "[key]")
    if len(key) >= 8:
        for i in range(0, len(key) - 7):
            if key[i:i + 8] in text:
                return "[server message withheld: it contained part of your key]"
    return text


# --------------------------------------------------------------------------------------
# HTTP
# --------------------------------------------------------------------------------------

def _join(base_url: str, path: str) -> str:
    return base_url.rstrip("/") + "/" + path.lstrip("/")


def _root(base_url: str) -> str:
    """Server root for native endpoints: the base URL without a trailing /v1."""
    b = base_url.rstrip("/")
    return b[:-3] if b.endswith("/v1") else b


def host_of(base_url: str) -> Optional[str]:
    try:
        return urllib.parse.urlsplit(base_url).hostname
    except ValueError:
        return None


def is_local_url(base_url: str) -> bool:
    """True for loopback, private, link-local, container-host and single-label hosts."""
    h = host_of(base_url) or ""
    if h in ("localhost", "host.containers.internal", "host.docker.internal") or h.endswith(".local") \
            or h.endswith(".internal") or "." not in h:
        return True
    try:
        ip = ipaddress.ip_address(h)
        return ip.is_private or ip.is_loopback or ip.is_link_local
    except ValueError:
        return False


def _auth_headers(wire: str, key: Optional[str], bearer_for_anthropic: bool = False) -> Dict[str, str]:
    h = {"User-Agent": USER_AGENT, "Accept": "application/json"}
    if wire == "anthropic":
        h["anthropic-version"] = ANTHROPIC_VERSION
        if key:
            if bearer_for_anthropic:
                h["Authorization"] = "Bearer " + key
            else:
                h["x-api-key"] = key
    elif key:
        h["Authorization"] = "Bearer " + key
    return h


def _server_message(raw: bytes) -> str:
    try:
        doc = json.loads(raw.decode("utf-8", "replace"))
        err = doc.get("error") if isinstance(doc, dict) else None
        if isinstance(err, dict):
            msg = err.get("message") or err.get("type") or ""
        elif isinstance(err, str):
            msg = err
        else:
            msg = (doc.get("message") or doc.get("detail") or "") if isinstance(doc, dict) else ""
        return str(msg)[:200]
    except (ValueError, AttributeError):
        return raw.decode("utf-8", "replace").strip()[:200]


def _request(method: str, url: str, headers: Dict[str, str], body: Optional[dict] = None,
             timeout: float = 20.0, key: Optional[str] = None) -> Any:
    """One HTTP call returning decoded JSON. Raises ProviderError, never anything else."""
    data = None
    headers = dict(headers)
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    shown = redact(url, key)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
    except urllib.error.HTTPError as exc:
        try:
            raw = exc.read()
        except Exception:  # noqa: BLE001 - body is best effort
            raw = b""
        msg = redact(_server_message(raw), key)
        code = exc.code
        suffix = f" Server said: {msg}" if msg else ""
        if code in (401, 403):
            raise ProviderError("auth", f"{shown} refused the request (HTTP {code}). Check the key and that "
                                        f"it belongs to this provider.{suffix}", code) from None
        if code == 404:
            raise ProviderError("not_found", f"{shown} does not exist (HTTP 404). Check the base URL "
                                             f"(it should end where /models and /chat/completions begin) "
                                             f"and the model id.{suffix}", code) from None
        if code == 429:
            raise ProviderError("rate_limited", f"{shown} is rate limiting or out of credit (HTTP 429). "
                                                f"Wait and retry.{suffix}", code) from None
        raise ProviderError("bad_response", f"{shown} answered HTTP {code}.{suffix}", code) from None
    except urllib.error.URLError as exc:
        reason = exc.reason
        if isinstance(reason, ssl.SSLError) or "CERTIFICATE" in str(reason).upper():
            raise ProviderError("tls", f"TLS failed for {shown}: {type(reason).__name__}. Check the URL "
                                       f"(https vs http) and the system clock.") from None
        raise ProviderError("unreachable", f"cannot reach {shown}: {redact(str(reason), key)}. Is the "
                                           f"server running and listening on 0.0.0.0?") from None
    except ssl.SSLError as exc:
        raise ProviderError("tls", f"TLS failed for {shown}: {type(exc).__name__}.") from None
    except (socket.timeout, TimeoutError):
        raise ProviderError("unreachable", f"{shown} did not answer within {int(timeout)} s.") from None
    except (ConnectionError, OSError) as exc:
        raise ProviderError("unreachable", f"cannot reach {shown}: {type(exc).__name__}.") from None
    except ValueError:
        raise ProviderError("bad_response", f"{shown} is not a valid URL.") from None
    try:
        return json.loads(raw.decode("utf-8"))
    except (ValueError, UnicodeDecodeError):
        raise ProviderError("bad_response", f"{shown} did not return JSON (is this the API base URL, "
                                            f"not a web page?).") from None


# --------------------------------------------------------------------------------------
# Pure parsers: decoded JSON -> fields
# --------------------------------------------------------------------------------------

_NON_TEXT_NAME = [
    ("embedding", re.compile(r"embed|(^|[-_/:.])(bge|e5|gte|minilm|nomic)([-_/:.]|$)", re.I)),
    ("rerank", re.compile(r"rerank", re.I)),
    ("audio", re.compile(r"whisper|(^|[-_/:.])(tts|stt|transcribe|audio|realtime|voxtral)([-_/:.]|$)", re.I)),
    ("image", re.compile(r"dall-e|(^|[-_/:.])(imagen|image|sdxl|flux|stable-diffusion|sora|veo)([-_/:.]|$)", re.I)),
    ("moderation", re.compile(r"moderation|(^|[-_/:.])(guard|shield)([-_/:.]|$)", re.I)),
    ("ocr", re.compile(r"(^|[-_/:.])ocr([-_/:.]|$)", re.I)),
]

_FAMILY_NAME = [
    ("anthropic", r"claude"), ("openai", r"(^|/)(gpt|o[1-9]|chatgpt|codex)([-_.:]|$)|gpt-oss"),
    ("google", r"gemini|gemma"), ("mistral", r"mistral|ministral|codestral|magistral|devstral|pixtral|voxtral"),
    ("meta", r"llama"), ("alibaba", r"qwen|qwq"), ("deepseek", r"deepseek"), ("xai", r"grok"),
    ("zhipu", r"glm"), ("moonshot", r"kimi|moonshot"), ("ibm", r"granite"), ("microsoft", r"(^|/)phi"),
    ("cohere", r"command|aya"), ("nvidia", r"nemotron"), ("minimax", r"minimax"),
]
_FAMILY_RX = [(f, re.compile(rx, re.I)) for f, rx in _FAMILY_NAME]
_IGNORED_OWNERS = {"system", "vllm", "library", "user", "organization-owner", "llamacpp", "llama.cpp",
                   "openai-internal", "local", "me", "default"}

SMALL_NAME = re.compile(r"(^|[-_/:.])(mini|flash|haiku|small|lite|nano|tiny|fast|instant|turbo)([-_/:.]|$)", re.I)
BIG_NAME = re.compile(r"(^|[-_/:.])(pro|opus|large|max|ultra|heavy|fable)([-_/:.]|$)", re.I)
_PARAMS_NAME = re.compile(r"(?<![a-z0-9.])(\d+(?:\.\d+)?)b(?![a-z0-9])", re.I)

ANTHROPIC_LINE_TIER = {"haiku": "workhorse", "sonnet": "stronger", "opus": "escalation",
                       "fable": "escalation", "mythos": "escalation"}


def _num(v) -> Optional[float]:
    if isinstance(v, bool) or v is None:
        return None
    try:
        d = Decimal(str(v).strip())
    except (InvalidOperation, ValueError):
        return None
    if not d.is_finite():
        return None
    return float(d)


def _per_token_to_mtok(v) -> Optional[float]:
    try:
        d = Decimal(str(v).strip())
    except (InvalidOperation, ValueError):
        return None
    if not d.is_finite():
        return None
    return float(round(d * Decimal(1000000), 6))


def _pos_int(v) -> Optional[int]:
    if isinstance(v, bool):
        return None
    try:
        i = int(v)
    except (TypeError, ValueError):
        return None
    return i if i > 0 else None


def name_kind(model_id: str) -> Optional[str]:
    """Non-text kind guessed from the id (embedding, rerank, audio, image, ...), or None."""
    for kind, rx in _NON_TEXT_NAME:
        if rx.search(model_id):
            return kind
    return None


def name_family(model_id: str) -> Optional[str]:
    for fam, rx in _FAMILY_RX:
        if rx.search(model_id):
            return fam
    return None


def name_params_b(model_id: str) -> Optional[float]:
    m = _PARAMS_NAME.search(model_id.replace("_", "-"))
    return float(m.group(1)) if m else None


def parse_ollama_size(s) -> Optional[float]:
    """Ollama ``details.parameter_size`` ("8.0B", "500M", "1.5T") -> billions."""
    m = re.match(r"^\s*([\d.]+)\s*([KMBT])\s*$", str(s or ""), re.I)
    if not m:
        return None
    n = float(m.group(1))
    return {"K": n / 1e6, "M": n / 1e3, "B": n, "T": n * 1e3}[m.group(2).upper()]


def fields_openrouter(e: dict) -> dict:
    """OpenRouter /api/v1/models: pricing per TOKEN (strings), architecture, supported_parameters.
    https://openrouter.ai/docs/api_reference/models"""
    out: Dict[str, Any] = {}
    pr = e.get("pricing")
    if isinstance(pr, dict) and ("prompt" in pr or "completion" in pr):
        i, o = _per_token_to_mtok(pr.get("prompt")), _per_token_to_mtok(pr.get("completion"))
        if i is not None and o is not None:
            if i < 0 or o < 0:
                out["notes"] = ["price is dynamic (set per request by the router): enter one yourself"]
            else:
                out.update(input_per_mtok=i, output_per_mtok=o, currency="USD")
    arch = e.get("architecture")
    if isinstance(arch, dict):
        ins = arch.get("input_modalities")
        outs = arch.get("output_modalities")
        if isinstance(ins, list):
            out["vision"] = "image" in ins
        if isinstance(outs, list) and outs:
            if "text" in outs:
                out["kind"] = "chat"
            elif "image" in outs:
                out["kind"] = "image"
            elif "audio" in outs:
                out["kind"] = "audio"
            elif "embeddings" in outs or "embedding" in outs:
                out["kind"] = "embedding"
    sp = e.get("supported_parameters")
    if isinstance(sp, list):
        out["tools"] = "tools" in sp
        out["json_mode"] = "response_format" in sp or "structured_outputs" in sp
    ctx = _pos_int(e.get("context_length"))
    if ctx is None and isinstance(e.get("top_provider"), dict):
        ctx = _pos_int(e["top_provider"].get("context_length"))
    if ctx:
        out["context"] = ctx
    mid = str(e.get("id", ""))
    if "/" in mid:
        out["family_hint"] = mid.split("/", 1)[0].replace("-ai", "").replace("x-ai", "xai")
    return out


def fields_together(e: dict) -> dict:
    """Together /v1/models: type, organization, context_length, pricing{input,output} per MILLION.
    https://docs.together.ai/reference/models-1"""
    out: Dict[str, Any] = {}
    pr = e.get("pricing")
    if isinstance(pr, dict) and "prompt" not in pr and ("input" in pr or "output" in pr):
        i, o = _num(pr.get("input")), _num(pr.get("output"))
        if i is not None and o is not None and (i > 0 or o > 0):
            out.update(input_per_mtok=i, output_per_mtok=o, currency="USD")
    t = e.get("type")
    if isinstance(t, str):
        tl = t.lower()
        if tl in ("chat", "language", "code"):
            out["kind"] = "chat"
        elif "embed" in tl:
            out["kind"] = "embedding"
        elif "rerank" in tl:
            out["kind"] = "rerank"
        elif tl in ("image", "video"):
            out["kind"] = "image"
        elif tl in ("audio", "transcribe", "tts", "stt"):
            out["kind"] = "audio"
        elif "moderation" in tl:
            out["kind"] = "moderation"
        elif tl in ("vlm",):
            out.update(kind="chat", vision=True)
        elif tl in ("llm",):
            out["kind"] = "chat"
        elif tl in ("embeddings",):
            out["kind"] = "embedding"
    org = e.get("organization")
    if isinstance(org, str) and org:
        out["family_hint"] = org.lower()
    return out


def fields_deepinfra(e: dict) -> dict:
    """DeepInfra /v1/openai/models?filter=with_meta: metadata{pricing,tags,context_length}.
    https://docs.deepinfra.com/api-reference/models/openai-models"""
    out: Dict[str, Any] = {}
    md = e.get("metadata")
    if not isinstance(md, dict):
        return out
    ctx = _pos_int(md.get("context_length"))
    if ctx:
        out["context"] = ctx
    pr = md.get("pricing")
    if isinstance(pr, dict):
        i = _num(pr.get("input_tokens", pr.get("input")))
        o = _num(pr.get("output_tokens", pr.get("output")))
        if i is not None and o is not None:
            out.update(input_per_mtok=i, output_per_mtok=o, currency="USD")
    tags = md.get("tags")
    if isinstance(tags, list):
        tl = [str(t).lower() for t in tags]
        if any("vision" in t or "image" == t for t in tl):
            out["vision"] = True
        if any("embed" in t for t in tl):
            out["kind"] = "embedding"
    return out


def fields_mistral(e: dict) -> dict:
    """Mistral /v1/models: capabilities{completion_chat, vision, function_calling, ...},
    max_context_length. https://docs.mistral.ai/api/endpoint/models"""
    out: Dict[str, Any] = {}
    cap = e.get("capabilities")
    if isinstance(cap, dict) and "completion_chat" in cap:
        if cap.get("completion_chat"):
            out["kind"] = "chat"
        else:
            out["kind"] = name_kind(str(e.get("id", ""))) or ("ocr" if cap.get("ocr") else "other")
        if "vision" in cap:
            out["vision"] = bool(cap.get("vision"))
        if "function_calling" in cap:
            out["tools"] = bool(cap.get("function_calling"))
    ctx = _pos_int(e.get("max_context_length"))
    if ctx and "id" in e and isinstance(e.get("capabilities"), dict):
        out["context"] = ctx
    if e.get("archived") is True or e.get("deprecation"):
        out["notes"] = ["marked archived or deprecated by the provider"]
    return out


def fields_anthropic(e: dict) -> dict:
    """Anthropic /v1/models: max_input_tokens, capabilities{image_input{supported}}, line,
    lifecycle. https://platform.claude.com/docs/en/api/models/list"""
    out: Dict[str, Any] = {"kind": "chat", "family_hint": "anthropic"}
    ctx = _pos_int(e.get("max_input_tokens"))
    if ctx:
        out["context"] = ctx
    cap = e.get("capabilities")
    if isinstance(cap, dict):
        img = cap.get("image_input")
        if isinstance(img, dict) and "supported" in img:
            out["vision"] = bool(img["supported"])
    line = e.get("line")
    if isinstance(line, str) and line.lower() in ANTHROPIC_LINE_TIER:
        out["tier_hint"] = ANTHROPIC_LINE_TIER[line.lower()]
        if line.lower() == "mythos":
            out["suggest"] = False
            out["notes"] = ["limited-access line: never suggested automatically"]
    lc = e.get("lifecycle")
    if lc in ("deprecated", "retired"):
        out.setdefault("notes", []).append(f"lifecycle: {lc}")
        if lc == "retired":
            out["suggest"] = False
    return out


def fields_xai(e: dict) -> dict:
    """xAI /v1/language-models: prices in US cents per 100 million tokens (divide by 10,000
    for dollars per million), input_modalities. https://docs.x.ai/docs/api-reference"""
    out: Dict[str, Any] = {}
    i = _num(e.get("prompt_text_token_price"))
    o = _num(e.get("completion_text_token_price"))
    if i is not None and o is not None:
        out.update(input_per_mtok=round(i / 10000, 6), output_per_mtok=round(o / 10000, 6), currency="USD")
    ins = e.get("input_modalities")
    if isinstance(ins, list):
        out["vision"] = "image" in ins
        out["kind"] = "chat"
    return out


def fields_generic(e: dict) -> dict:
    """Context fields used by vLLM (max_model_len), Groq (context_window), llama.cpp
    (meta.n_ctx_train, meta.n_params), LM Studio and others; owned_by as a family hint."""
    out: Dict[str, Any] = {}
    for k in ("context_length", "context_window", "max_model_len", "max_context_length", "max_input_tokens"):
        v = _pos_int(e.get(k))
        if v:
            out["context"] = v
            break
    meta = e.get("meta")
    if isinstance(meta, dict):
        if "context" not in out:
            v = _pos_int(meta.get("n_ctx_train"))
            if v:
                out["context"] = v
        n = _num(meta.get("n_params"))
        if n:
            out["params_b"] = round(n / 1e9, 2)
        out["local"] = True
    owner = e.get("owned_by")
    if isinstance(owner, str) and owner.lower() not in _IGNORED_OWNERS and owner:
        out["family_hint"] = owner.lower()
    return out


_PARSERS: List[Callable[[dict], dict]] = [fields_generic, fields_together, fields_deepinfra,
                                          fields_mistral, fields_xai, fields_openrouter]


def parse_model_entry(e: dict, wire: str = "openai") -> Optional[ModelInfo]:
    """One listing entry -> ModelInfo. Field sniffing, so a proxy re-serving a rich
    listing (or a server we do not know) still yields what it carries."""
    if not isinstance(e, dict):
        return None
    mid = e.get("id") or e.get("name") or e.get("model")
    if not isinstance(mid, str) or not mid:
        return None
    if mid.startswith("models/"):
        mid = mid[len("models/"):]
    merged: Dict[str, Any] = {}
    notes: List[str] = []
    parsers = [fields_anthropic] if wire == "anthropic" else _PARSERS
    for p in parsers:
        f = p(e)
        notes.extend(f.pop("notes", []))
        for k, v in f.items():
            if v is not None:
                merged[k] = v
    m = ModelInfo(id=mid, notes=notes)
    for k, v in merged.items():
        setattr(m, k, v)
    _finish(m)
    return m


def _finish(m: ModelInfo) -> None:
    """Derive embedding/kind/family/params from names when the listing did not say."""
    if m.kind is None:
        k = name_kind(m.id)
        if k:
            m.kind = k
            m.guesses.append("kind")
    if m.kind is not None:
        m.embedding = m.kind == "embedding"
    else:
        m.embedding = None
    fam = name_family(m.id)
    if fam:
        m.family_hint = fam
    elif m.family_hint:
        m.family_hint = re.sub(r"[^a-z0-9]", "", m.family_hint.lower()) or None
    if m.params_b is None:
        p = name_params_b(m.id)
        if p:
            m.params_b = p
            m.guesses.append("params_b")


def parse_models(doc: Any, wire: str = "openai") -> Tuple[List[ModelInfo], Optional[str]]:
    """A listing response -> (models, next-page cursor). Accepts {"data": [...]},
    {"models": [...]} and a bare list (Together)."""
    if isinstance(doc, list):
        items = doc
    elif isinstance(doc, dict):
        items = doc.get("data") if isinstance(doc.get("data"), list) else doc.get("models", [])
    else:
        raise ProviderError("bad_response", "the model listing is not a JSON list or object")
    if not isinstance(items, list):
        raise ProviderError("bad_response", "the model listing has no 'data' list")
    models = [m for m in (parse_model_entry(e, wire) for e in items) if m is not None]
    cursor = None
    if isinstance(doc, dict) and doc.get("has_more") and doc.get("last_id"):
        cursor = str(doc["last_id"])
    return models, cursor


def parse_ollama_tags(doc: Any) -> Dict[str, dict]:
    """Ollama GET /api/tags -> {name: fields}. https://docs.ollama.com/api/tags"""
    out: Dict[str, dict] = {}
    for e in (doc or {}).get("models", []) if isinstance(doc, dict) else []:
        if not isinstance(e, dict):
            continue
        name = e.get("name") or e.get("model")
        det = e.get("details") if isinstance(e.get("details"), dict) else {}
        f: Dict[str, Any] = {"local": True}
        p = parse_ollama_size(det.get("parameter_size"))
        if p:
            f["params_b"] = p
        if det.get("quantization_level"):
            f["quantization"] = str(det["quantization_level"])
        if isinstance(name, str):
            out[name] = f
    return out


def parse_ollama_show(doc: Any) -> dict:
    """Ollama POST /api/show -> fields: capabilities, trained context (<arch>.context_length),
    configured num_ctx, parameter size. https://docs.ollama.com/api-reference/show-model-details"""
    f: Dict[str, Any] = {"local": True}
    if not isinstance(doc, dict):
        return f
    caps = doc.get("capabilities")
    if isinstance(caps, list):
        if "completion" in caps:
            f["kind"] = "chat"
        elif "embedding" in caps:
            f["kind"] = "embedding"
        f["vision"] = "vision" in caps
        f["tools"] = "tools" in caps
    mi = doc.get("model_info") if isinstance(doc.get("model_info"), dict) else {}
    arch = mi.get("general.architecture")
    trained = _pos_int(mi.get(f"{arch}.context_length")) if arch else None
    if trained is None:
        for k, v in mi.items():
            if k.endswith(".context_length"):
                trained = _pos_int(v)
                break
    num_ctx = None
    params = doc.get("parameters")
    if isinstance(params, str):
        m = re.search(r"(?m)^\s*num_ctx\s+(\d+)", params)
        if m:
            num_ctx = int(m.group(1))
    if num_ctx:
        f["context"] = num_ctx
        if trained and trained > num_ctx:
            f["notes"] = [f"configured context {num_ctx} of a trained {trained}"]
    elif trained:
        f["context"] = trained
        f["notes"] = [f"trained context {trained}; the server's own context setting "
                      "(OLLAMA_CONTEXT_LENGTH) may be lower"]
    det = doc.get("details") if isinstance(doc.get("details"), dict) else {}
    p = parse_ollama_size(det.get("parameter_size"))
    if p:
        f["params_b"] = p
    if det.get("family"):
        f["family_hint"] = str(det["family"])
    return f


def parse_llamacpp_props(doc: Any) -> dict:
    """llama.cpp GET /props -> allocated context and modalities.
    https://github.com/ggml-org/llama.cpp/blob/master/tools/server/README.md"""
    f: Dict[str, Any] = {"local": True}
    if not isinstance(doc, dict):
        return f
    dgs = doc.get("default_generation_settings")
    if isinstance(dgs, dict):
        n = _pos_int(dgs.get("n_ctx"))
        if n:
            f["context"] = n
    mod = doc.get("modalities")
    if isinstance(mod, dict) and "vision" in mod:
        f["vision"] = bool(mod["vision"])
    return f


def parse_lmstudio_models(doc: Any) -> Dict[str, dict]:
    """LM Studio GET /api/v0/models -> {id: fields}: type (llm|vlm|embeddings),
    max_context_length, quantization. https://lmstudio.ai/docs/api/rest-api"""
    out: Dict[str, dict] = {}
    for e in (doc or {}).get("data", []) if isinstance(doc, dict) else []:
        if not isinstance(e, dict) or not e.get("id"):
            continue
        f: Dict[str, Any] = {"local": True}
        t = str(e.get("type", "")).lower()
        if t == "embeddings":
            f["kind"] = "embedding"
        elif t in ("llm", "vlm"):
            f["kind"] = "chat"
            f["vision"] = t == "vlm"
        c = _pos_int(e.get("loaded_context_length")) or _pos_int(e.get("max_context_length"))
        if c:
            f["context"] = c
        if e.get("publisher"):
            f["family_hint"] = str(e["publisher"])
        out[str(e["id"])] = f
    return out


def _merge(m: ModelInfo, f: dict, source: str, override: bool = True) -> None:
    notes = f.pop("notes", [])
    f.pop("quantization", None)
    changed = False
    for k, v in f.items():
        if v is None or not hasattr(m, k):
            continue
        if k == "kind" and v:
            if "kind" in m.guesses:
                m.guesses.remove("kind")
        if k == "params_b" and "params_b" in m.guesses:
            m.guesses.remove("params_b")
        if override or getattr(m, k) is None:
            setattr(m, k, v)
            changed = True
    m.notes.extend(notes)
    if changed and source not in m.source:
        m.source += ", " + source
    if m.kind is not None:
        m.embedding = m.kind == "embedding"


# --------------------------------------------------------------------------------------
# Listing (network)
# --------------------------------------------------------------------------------------

def list_models(base_url: str, wire: str = "openai", key: Optional[str] = None,
                timeout: float = 20.0, enrich: bool = True) -> List[ModelInfo]:
    """List models at an endpoint and normalise their metadata.

    Raises ProviderError for the main listing; native enrichment endpoints are
    optional and their failures are ignored.
    """
    if wire not in WIRES:
        raise ProviderError("bad_response", f"unknown wire {wire!r}; use one of {', '.join(WIRES)}")
    host = host_of(base_url) or ""
    if wire == "anthropic":
        models: List[ModelInfo] = []
        cursor = None
        bearer = False
        for _ in range(50):
            url = _join(base_url, "models") + "?limit=1000" + (f"&after_id={urllib.parse.quote(cursor)}" if cursor else "")
            try:
                doc = _request("GET", url, _auth_headers(wire, key, bearer), timeout=timeout, key=key)
            except ProviderError as exc:
                if exc.kind == "auth" and not bearer and key:
                    bearer = True  # newer keys may require Authorization: Bearer
                    continue
                raise
            page, cursor = parse_models(doc, wire)
            models.extend(page)
            if not cursor:
                break
    else:
        url = _join(base_url, "models")
        if host.endswith("deepinfra.com"):
            url += "?filter=with_meta"
        doc = _request("GET", url, _auth_headers(wire, key), timeout=timeout, key=key)
        models, _ = parse_models(doc, wire)
    local = is_local_url(base_url)
    for m in models:
        m.local = m.local or local
    if enrich:
        _enrich(models, base_url, wire, key, timeout, local, host)
    return models


def _try(method, url, wire, key, timeout, body=None):
    try:
        return _request(method, url, _auth_headers(wire, key), body=body, timeout=min(timeout, 10.0), key=key)
    except ProviderError:
        return None


def _enrich(models, base_url, wire, key, timeout, local, host):
    by_id = {m.id: m for m in models}
    if wire == "openai" and host.endswith("x.ai"):
        doc = _try("GET", _join(base_url, "language-models"), wire, key, timeout)
        for e in (doc or {}).get("models", []) if isinstance(doc, dict) else []:
            if isinstance(e, dict) and e.get("id") in by_id:
                _merge(by_id[e["id"]], fields_xai(e), "xai language-models")
    if not local or wire != "openai":
        return
    root = _root(base_url)
    tags = _try("GET", root + "/api/tags", wire, key, timeout)
    if isinstance(tags, dict) and isinstance(tags.get("models"), list):
        tag_fields = parse_ollama_tags(tags)
        for i, m in enumerate(models):
            if m.id in tag_fields:
                _merge(m, dict(tag_fields[m.id]), "ollama /api/tags")
            if i < 40:  # bound the number of calls on a large local library
                show = _try("POST", root + "/api/show", wire, key, timeout, body={"model": m.id})
                if isinstance(show, dict):
                    _merge(m, parse_ollama_show(show), "ollama /api/show")
        return
    props = _try("GET", root + "/props", wire, key, timeout)
    if isinstance(props, dict) and "default_generation_settings" in props and len(models) == 1:
        _merge(models[0], parse_llamacpp_props(props), "llama.cpp /props")
        return
    lms = _try("GET", root + "/api/v0/models", wire, key, timeout)
    if isinstance(lms, dict):
        for mid, f in parse_lmstudio_models(lms).items():
            if mid in by_id:
                _merge(by_id[mid], f, "lmstudio /api/v0")


def apply_hints(models: Iterable[ModelInfo], hints: Optional["_hints.Hints"], host: Optional[str] = None) -> None:
    """Fill fields the listing left empty from the hints table. Prices from hints are
    labelled in ``price_source`` so the wizard can show where they came from."""
    if hints is None:
        return
    for m in models:
        e = hints.lookup(m.id, host)
        if e is None:
            continue
        used = []
        if m.tier_hint is None and e.tier:
            m.tier_hint = e.tier
            used.append("tier")
        if m.vision is None and e.vision is not None:
            m.vision = e.vision
            used.append("vision")
        if m.context is None and e.context:
            m.context = e.context
            used.append("context")
        if not m.family_hint and e.vendor_family:
            m.family_hint = e.vendor_family
        if not e.suggest:
            m.suggest = False
        if not m.priced and e.price_applies(host):
            m.input_per_mtok = e.input_per_mtok
            m.output_per_mtok = e.output_per_mtok
            m.currency = e.currency
            m.price_source = hints.label(e)
            used.append("price")
        if e.note:
            m.notes.append(e.note)
        if used:
            m.source += f", hints ({'/'.join(used)})"


# --------------------------------------------------------------------------------------
# Live probes
# --------------------------------------------------------------------------------------

PROBE_SYSTEM = (
    "You are one step of an agent loop. Reply with exactly one JSON object and nothing else: "
    '{"thought": "<one short sentence>", "tool": "<tool name>", "params": {<arguments>}}. '
    "Available tools: add(a, b) returns a + b; done(answer) ends the task.")
PROBE_TASK = "Task: compute 2 + 3. Choose the next tool call."


def _strip_reasoning(text: str) -> str:
    text = re.sub(r"(?s)<think>.*?</think>", "", text or "").strip()
    text = re.sub(r"(?s)^```(?:json)?\s*(.*?)\s*```$", r"\1", text).strip()
    return text


def _first_object(text: str) -> Optional[dict]:
    """The first balanced JSON object in text, or None (same leniency as the node's parser)."""
    start = text.find("{")
    while start != -1:
        depth, in_str, esc = 0, False, False
        for i in range(start, len(text)):
            c = text[i]
            if in_str:
                if esc:
                    esc = False
                elif c == "\\":
                    esc = True
                elif c == '"':
                    in_str = False
            elif c == '"':
                in_str = True
            elif c == "{":
                depth += 1
            elif c == "}":
                depth -= 1
                if depth == 0:
                    try:
                        obj = json.loads(text[start:i + 1])
                        if isinstance(obj, dict):
                            return obj
                    except ValueError:
                        pass
                    break
        start = text.find("{", start + 1)
    return None


def check_action_json(text: str) -> Tuple[bool, bool, str]:
    """(parseable, strict, why) for a reply meant to be one {"thought","tool","params"} object."""
    raw = (text or "").strip()
    if not raw:
        return False, False, "empty reply"
    strict = False
    try:
        strict = isinstance(json.loads(raw), dict)
    except ValueError:
        pass
    obj = _first_object(_strip_reasoning(raw))
    if obj is None:
        return False, False, "no JSON object in the reply"
    missing = [k for k in ("thought", "tool", "params") if k not in obj]
    if missing:
        return False, strict, "JSON object lacks " + ", ".join(missing)
    if not isinstance(obj.get("params"), dict):
        return False, strict, "'params' is not an object"
    return True, strict, "ok"


def _chat_body(wire, model, system, user_content, max_tokens, extra=None):
    if wire == "anthropic":
        body = {"model": model, "max_tokens": max_tokens,
                "messages": [{"role": "user", "content": user_content}]}
        if system:
            body["system"] = system
    else:
        msgs = ([{"role": "system", "content": system}] if system else []) + \
               [{"role": "user", "content": user_content}]
        body = {"model": model, "messages": msgs, "max_tokens": max_tokens, "temperature": 0}
    if extra:
        body.update(extra)
    return body


def _reply_text(wire, doc) -> Tuple[str, bool]:
    """(text, usage_present) from a chat response."""
    if not isinstance(doc, dict):
        raise ProviderError("bad_response", "the chat response is not a JSON object")
    if wire == "anthropic":
        parts = doc.get("content")
        if not isinstance(parts, list):
            raise ProviderError("bad_response", "the response has no 'content' list")
        text = "".join(p.get("text", "") for p in parts if isinstance(p, dict) and p.get("type") == "text")
        u = doc.get("usage") or {}
        return text, isinstance(u, dict) and "input_tokens" in u and "output_tokens" in u
    ch = doc.get("choices")
    if not isinstance(ch, list) or not ch or not isinstance(ch[0], dict):
        raise ProviderError("bad_response", "the response has no 'choices'")
    msg = ch[0].get("message") or {}
    text = msg.get("content") if isinstance(msg, dict) else None
    if isinstance(text, list):
        text = "".join(p.get("text", "") for p in text if isinstance(p, dict))
    u = doc.get("usage") or {}
    return str(text or ""), isinstance(u, dict) and "prompt_tokens" in u and "completion_tokens" in u


def _chat(base_url, wire, key, body, timeout):
    path = "messages" if wire == "anthropic" else "chat/completions"
    url = _join(base_url, path)
    try:
        return _request("POST", url, _auth_headers(wire, key), body=body, timeout=timeout, key=key)
    except ProviderError as exc:
        if exc.kind == "auth" and wire == "anthropic" and key:
            return _request("POST", url, _auth_headers(wire, key, True), body=body, timeout=timeout, key=key)
        if exc.kind == "bad_response" and exc.status == 400 and wire == "openai":
            # Some models refuse max_tokens or temperature: retry once with the newer field.
            b = dict(body)
            b.pop("temperature", None)
            b["max_completion_tokens"] = b.pop("max_tokens", 300)
            return _request("POST", url, _auth_headers(wire, key), body=b, timeout=timeout, key=key)
        raise


def probe_chat(base_url: str, wire: str, key: Optional[str], model: str, timeout: float = 90.0,
               try_json_mode: Optional[bool] = None) -> ProbeResult:
    """Prove what crane's loop needs: (a) a completion with usage counts, (b) one
    parseable {"thought","tool","params"} object on demand, (c) latency.

    ``try_json_mode``: True or None (unknown) also tries response_format json_object
    on the openai wire; False skips it. Never raises.
    """
    r = ProbeResult(ok=False, model=model)
    try:
        t0 = time.monotonic()
        doc = _chat(base_url, wire, key, _chat_body(wire, model, None, "Reply with the single word: ready", 300),
                    timeout)
        r.latency_ms = int((time.monotonic() - t0) * 1000)
        text, usage = _reply_text(wire, doc)
        r.chat_ok = bool(text.strip())
        r.usage_ok = usage
        if not r.chat_ok:
            r.detail.append("plain completion returned no text (a reasoning model may need a larger "
                            "token budget)")
        if not usage:
            r.detail.append("no usage counts in the response: crane cannot meter this model's spend")
        doc = _chat(base_url, wire, key, _chat_body(wire, model, PROBE_SYSTEM, PROBE_TASK, 400), timeout)
        text, _ = _reply_text(wire, doc)
        r.json_ok, r.json_strict, why = check_action_json(text)
        r.detail.append(f"JSON step without response_format: {why}" + (" (strict)" if r.json_strict else ""))
        if wire == "openai" and try_json_mode is not False:
            try:
                doc = _chat(base_url, wire, key,
                            _chat_body(wire, model, PROBE_SYSTEM, PROBE_TASK, 400,
                                       {"response_format": {"type": "json_object"}}), timeout)
                text, _ = _reply_text(wire, doc)
                ok, strict, why = check_action_json(text)
                r.json_mode = ok
                r.detail.append(f"JSON step with response_format json_object: {why}")
                if ok and not r.json_ok:
                    r.json_ok = True
            except ProviderError as exc:
                r.json_mode = False
                r.detail.append(f"response_format json_object not accepted ({exc.kind})")
        r.ok = r.chat_ok and r.usage_ok and r.json_ok
    except ProviderError as exc:
        r.error_kind, r.error = exc.kind, redact(str(exc.args[0]), key)
    except Exception as exc:  # noqa: BLE001 - a probe never raises to the user
        r.error_kind, r.error = "bad_response", f"unexpected {type(exc).__name__}"
    return r


def _png(width: int, height: int, rgb: Tuple[int, int, int]) -> bytes:
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)
    row = b"\x00" + bytes(rgb) * width
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(row * height)) + chunk(b"IEND", b""))


PROBE_PNG = _png(32, 32, (220, 20, 20))


def probe_vision(base_url: str, wire: str, key: Optional[str], model: str, timeout: float = 90.0) -> ProbeResult:
    """Send a small solid red PNG and check the model names its colour. Never raises."""
    r = ProbeResult(ok=False, model=model)
    b64 = base64.b64encode(PROBE_PNG).decode("ascii")
    q = "What is the colour of this image? Answer with one word."
    if wire == "anthropic":
        content = [{"type": "image", "source": {"type": "base64", "media_type": "image/png", "data": b64}},
                   {"type": "text", "text": q}]
    else:
        content = [{"type": "text", "text": q},
                   {"type": "image_url", "image_url": {"url": "data:image/png;base64," + b64}}]
    try:
        t0 = time.monotonic()
        doc = _chat(base_url, wire, key, _chat_body(wire, model, None, content, 300), timeout)
        r.latency_ms = int((time.monotonic() - t0) * 1000)
        text, r.usage_ok = _reply_text(wire, doc)
        r.chat_ok = bool(text.strip())
        r.vision_ok = "red" in text.lower()
        r.ok = r.vision_ok
        r.detail.append("named the colour" if r.vision_ok else "did not name the colour red")
    except ProviderError as exc:
        r.vision_ok = False
        r.error_kind, r.error = exc.kind, redact(str(exc.args[0]), key)
    except Exception as exc:  # noqa: BLE001
        r.vision_ok = False
        r.error_kind, r.error = "bad_response", f"unexpected {type(exc).__name__}"
    return r


def apply_probe(m: ModelInfo, r: ProbeResult) -> None:
    """Record a chat probe on the model's metadata."""
    m.probe = "passed" if r.ok else "failed"
    if r.json_mode is not None:
        m.json_mode = r.json_mode


# --------------------------------------------------------------------------------------
# Role suggestion
# --------------------------------------------------------------------------------------

TEXT_FLOOR_CTX = 16384
PREFERRED_CTX = 32768
SMALL_FLOOR_CTX = 8192
ROLES = ("workhorse", "stronger", "escalation", "small", "vision", "audit")


@dataclass
class Pick:
    role: str
    ref: Optional[str]
    reason: str
    runner_up: Optional[str] = None
    runner_up_reason: Optional[str] = None
    guessed: bool = False


@dataclass
class Suggestion:
    picks: Dict[str, Pick] = field(default_factory=dict)
    audit: List[Pick] = field(default_factory=list)
    notes: List[str] = field(default_factory=list)
    needs_price: List[str] = field(default_factory=list)
    excluded: List[Tuple[str, str]] = field(default_factory=list)

    def roles(self) -> Dict[str, Any]:
        """The ``roles:`` mapping for crane.yaml."""
        out: Dict[str, Any] = {r: (self.picks[r].ref if r in self.picks else None)
                               for r in ("workhorse", "stronger", "escalation", "small", "vision")}
        out["audit"] = [p.ref for p in self.audit if p.ref]
        return out

    def as_text(self) -> str:
        lines = []
        for r in ("workhorse", "stronger", "escalation", "small", "vision"):
            p = self.picks.get(r)
            if p is None:
                continue
            lines.append(f"  {r:<10} {p.ref or '(none)'}")
            lines.append(f"  {'':<10}   why: {p.reason}")
            if p.runner_up:
                lines.append(f"  {'':<10}   runner-up: {p.runner_up}" +
                             (f" ({p.runner_up_reason})" if p.runner_up_reason else ""))
        for i, p in enumerate(self.audit, 1):
            lines.append(f"  audit #{i:<3} {p.ref}")
            lines.append(f"  {'':<10}   why: {p.reason}")
            if p.runner_up:
                lines.append(f"  {'':<10}   runner-up: {p.runner_up}")
        for n in self.notes:
            lines.append("  note: " + n)
        if self.needs_price:
            lines.append("  needs a price before crane may use it: " + ", ".join(self.needs_price))
        for ref, why in self.excluded:
            lines.append(f"  not a text-role candidate: {ref} ({why})")
        return "\n".join(lines)


def _price_txt(m: ModelInfo) -> str:
    if not m.priced:
        return "unpriced"
    if m.input_per_mtok == 0 and m.output_per_mtok == 0:
        return "free (local)" if m.local else "free"
    cur = "$" if (m.currency or "USD") == "USD" else (m.currency + " ")
    return f"{cur}{m.input_per_mtok:g}/{cur}{m.output_per_mtok:g} per Mtok"


def _ctx_txt(m: ModelInfo) -> str:
    if m.context is None:
        return "context unknown"
    return f"{m.context / 1000:g}k context" if m.context >= 1000 else f"{m.context}-token context"


def _name_rank(m: ModelInfo) -> int:
    if BIG_NAME.search(m.id):
        return 1
    if SMALL_NAME.search(m.id):
        return -1
    return 0


def _tier_rank(m: ModelInfo) -> Optional[int]:
    return _hints.TIER_RANK.get(m.tier_hint) if m.tier_hint else None


def _cap_key(m: ModelInfo):
    """Capability order (higher = more capable). List price first among paid models (the
    best vendor-neutral proxy within a market), then a known tier (vendor line or hints),
    then parameter count (local models), then, last, the name."""
    paid = 1 if (m.blended or 0) > 0 else 0
    t = _tier_rank(m)
    return (paid, m.blended or 0.0, -1 if t is None else t, m.params_b or 0.0, _name_rank(m), m.ref)


def _family(m: ModelInfo) -> str:
    return m.family_hint or ("provider:" + (m.provider or "?"))


def _cap_reason(m: ModelInfo) -> Tuple[str, bool]:
    """What made this model rank as capable, and whether it was only the name."""
    bits = []
    if (m.blended or 0) > 0:
        bits.append(f"list price {_price_txt(m)}")
    if m.tier_hint:
        bits.append(f"tier '{m.tier_hint}' from " + ("the hints table" if re.search(r"hints \([^)]*tier", m.source)
                                                      else "the vendor's model line"))
    if m.params_b:
        bits.append(f"{m.params_b:g}B parameters" + (" (guessed from the name)" if "params_b" in m.guesses else ""))
    if not bits:
        r = _name_rank(m)
        if r:
            return ("guessed from the name ('" + ("larger" if r > 0 else "smaller") + "-model' word in the id)"), True
        return "no capability signal at all; order is arbitrary", True
    return ", ".join(bits), False


def _floor(m: ModelInfo, min_ctx: int) -> Optional[str]:
    """Why m fails the text-role floor, or None if it passes."""
    if m.kind is not None and m.kind != "chat":
        return f"{m.kind} model" + (" (guessed from the name)" if "kind" in m.guesses else "")
    if m.context is not None and m.context < min_ctx:
        return f"context {m.context} < {min_ctx}"
    if not m.suggest:
        return "marked never-suggest (limited access or retired)"
    if m.probe == "failed":
        return "failed the live JSON probe"
    return None


def suggest_roles(models: List[ModelInfo], hints: Optional["_hints.Hints"] = None) -> Suggestion:
    """Suggest a model for every role, each with a one-line reason and a runner-up.

    Rule: workhorse = cheapest model clearing the floor (preferring ones whose probe
    passed); stronger = cheapest clearly-more-capable model; escalation = most capable;
    small = cheapest clearing a lower floor; vision = cheapest with image input;
    audit = up to three capable models from distinct vendor families.
    Unpriced models are never picked: they are listed in ``needs_price``.
    """
    s = Suggestion()
    if hints is not None:
        apply_hints(models, hints)
    pool: List[ModelInfo] = []
    small_pool: List[ModelInfo] = []
    for m in models:
        if m.kind is not None and m.kind != "chat":
            s.excluded.append((m.ref, _floor(m, 0) or m.kind))
            continue
        if not m.priced:
            s.needs_price.append(m.ref)
            continue
        if _floor(m, SMALL_FLOOR_CTX) is None:
            small_pool.append(m)
        why = _floor(m, TEXT_FLOOR_CTX)
        if why is None:
            pool.append(m)
        elif m.probe == "failed" or not m.suggest:
            s.excluded.append((m.ref, why))
    if not pool:
        s.notes.append("no priced chat model clears the floor (chat-capable, context >= 16k): "
                       "no role can be suggested. Add a model, or give the unpriced ones a price.")
        return s
    unknown_ctx = [m.ref for m in pool if m.context is None]
    if unknown_ctx:
        s.notes.append("context unknown for " + ", ".join(unknown_ctx[:5]) +
                       (" and others" if len(unknown_ctx) > 5 else "") +
                       ": allowed, but make sure the server is configured for 16k tokens or more")

    def wh_key(m):
        probe = {"passed": 0, None: 1}.get(m.probe, 2)
        return (probe, m.blended, 1 if (m.params_b is not None and m.params_b < 8) else 0,
                1 if (m.context is not None and m.context < PREFERRED_CTX) else 0,
                _name_rank(m), m.params_b or 0.0, m.ref)

    ranked = sorted(pool, key=wh_key)
    wh = ranked[0]
    bits = [f"cheapest model with >= {TEXT_FLOOR_CTX // 1024}k context" if wh.context else
            "cheapest chat model (context unknown)"]
    if wh.probe == "passed":
        bits.append("that passed the JSON probe")
    reason = " ".join(bits) + f": {_price_txt(wh)}, {_ctx_txt(wh)}"
    guessed = False
    if len(ranked) > 1 and ranked[1].blended == wh.blended:
        tie = ranked[1]
        if (wh.params_b or 0) != (tie.params_b or 0) and wh.params_b:
            reason += f"; tie on price broken by size ({wh.params_b:g}B" + \
                      (", guessed from the name" if "params_b" in wh.guesses else "") + ")"
        elif _name_rank(wh) != _name_rank(tie):
            reason += "; tie on price broken by the name (guessed from the name)"
            guessed = True
    s.picks["workhorse"] = Pick("workhorse", wh.ref, reason,
                                ranked[1].ref if len(ranked) > 1 else None,
                                (f"{_price_txt(ranked[1])}, {_ctx_txt(ranked[1])}") if len(ranked) > 1 else None,
                                guessed)

    if len(pool) == 1:
        one = wh.ref
        for r in ("stronger", "escalation", "small"):
            s.picks[r] = Pick(r, one, "only one usable text model")
        s.notes.append(f"only one usable text model ({one}): every text role uses it. That costs "
                       "escalation headroom (a hard step cannot move to a stronger model) and the "
                       "audit committee is three seats of one model, so its votes are not independent.")
    else:
        # stronger: cheapest model clearly above the workhorse
        def clearly_stronger(m) -> Optional[Tuple[str, bool]]:
            if m is wh:
                return None
            wp, mp = wh.blended or 0.0, m.blended or 0.0
            wt, mt = _tier_rank(wh), _tier_rank(m)
            if mt is not None and wt is not None and mt > wt:
                return f"tier '{m.tier_hint}' above the workhorse's '{wh.tier_hint}'", False
            if wp > 0 and mp >= 3 * wp:
                return f"price {_price_txt(m)} is {mp / wp:.1f}x the workhorse's", False
            if wp == 0 and mp > 0:
                return f"a paid hosted model ({_price_txt(m)}) above a free local workhorse; price " \
                       f"taken as the capability signal", False
            if wp == 0 and mp == 0 and m.params_b and wh.params_b and m.params_b >= 1.5 * wh.params_b:
                g = "params_b" in m.guesses or "params_b" in wh.guesses
                return (f"{m.params_b:g}B vs {wh.params_b:g}B parameters" +
                        (" (sizes guessed from the name)" if g else "")), g
            if mt is None and wt is None and mp == wp and not (m.params_b and wh.params_b) \
                    and _name_rank(m) > _name_rank(wh):
                return "guessed from the name ('" + m.id + "' reads as a larger model)", True
            return None

        stronger = [(m, clearly_stronger(m)) for m in pool]
        stronger = sorted([(m, w) for m, w in stronger if w], key=lambda mw: (mw[0].blended, -_cap_key(mw[0])[2],
                                                                              -(mw[0].params_b or 0), mw[0].ref))
        if stronger:
            m, (why, g) = stronger[0]
            s.picks["stronger"] = Pick("stronger", m.ref, "cheapest clearly stronger model: " + why,
                                       stronger[1][0].ref if len(stronger) > 1 else None, None, g)
        else:
            s.picks["stronger"] = Pick("stronger", wh.ref, "no model is clearly stronger than the workhorse "
                                                           "(not 3x the price, no higher tier, not larger)")
        top = sorted(pool, key=_cap_key, reverse=True)
        best = top[0]
        why, g = _cap_reason(best)
        s.picks["escalation"] = Pick("escalation", best.ref, "most capable available: " + why,
                                     top[1].ref if len(top) > 1 else None, _cap_reason(top[1])[0] if len(top) > 1 else None, g)
        if best is wh:
            s.notes.append("the workhorse is also the most capable model: there is no escalation headroom")

        sp = sorted(small_pool, key=lambda m: (m.blended, 0 if m.probe == "passed" else 1,
                                               m.params_b if m.params_b else 1e9, -_name_rank(m) if _name_rank(m) < 0 else 0, m.ref))
        sm = sp[0]
        s.picks["small"] = Pick("small", sm.ref,
                                f"cheapest model with >= {SMALL_FLOOR_CTX // 1024}k context: {_price_txt(sm)}" +
                                (f", {sm.params_b:g}B" if sm.params_b else ""),
                                sp[1].ref if len(sp) > 1 else None)

    # vision
    vis = [m for m in pool if m.vision is True]
    if vis:
        vis.sort(key=lambda m: (0 if m is wh else 1, m.blended, m.ref))
        v = vis[0]
        src = "the hints table" if re.search(r"hints \([^)]*vision", v.source) else (
            "the vision probe" if "vision probe" in v.source else "the provider's listing")
        why = ("the workhorse itself accepts images, so no second model is needed" if v is wh
               else f"cheapest model with image input: {_price_txt(v)}")
        s.picks["vision"] = Pick("vision", v.ref, why + f"; image input per {src}",
                                 vis[1].ref if len(vis) > 1 else None)
    else:
        unknown = [m.ref for m in pool if m.vision is None]
        s.picks["vision"] = Pick("vision", None,
                                 "no model is known to accept images: image input will be refused" +
                                 (". Run the vision probe to check " + ", ".join(unknown[:3]) if unknown else ""))

    # audit committee
    top = sorted(pool, key=_cap_key, reverse=True)
    seen_fam: Dict[str, ModelInfo] = {}
    for m in top:
        seen_fam.setdefault(_family(m), m)
    distinct = list(seen_fam.values())[:3]
    seats = list(distinct)
    for m in top:
        if len(seats) >= 3:
            break
        if m not in seats:
            seats.append(m)
    while len(seats) < 3:
        seats.append(top[0])
    for i, m in enumerate(seats):
        fam = _family(m)
        repeat = sum(1 for x in seats[:i] if _family(x) == fam) > 0
        why, g = _cap_reason(m)
        alt = next((x.ref for x in top if x not in seats and _family(x) == fam), None)
        fam_src = " (family read from the model id)" if name_family(m.id) else (
            " (family unknown: the provider id stands in)" if fam.startswith("provider:") else "")
        s.audit.append(Pick("audit", m.ref, f"{'repeat of' if repeat else 'top of'} vendor family '{fam}'"
                                            f"{fam_src}: {why}", alt, None, g))
    nfam = len({_family(m) for m in seats})
    if nfam < 3:
        s.notes.append(f"degraded diversity: the audit committee has {nfam} distinct vendor "
                       f"famil{'y' if nfam == 1 else 'ies'} for 3 seats, so its votes are less "
                       "independent. A model from another vendor would fix this.")
    return s


# --------------------------------------------------------------------------------------
# crane.yaml helpers used by the CLI and the wizard
# --------------------------------------------------------------------------------------

PROVIDER_ID_RX = re.compile(r"^[a-z][a-z0-9_]{0,30}$")
RESERVED_IDS = {"gateway", "default"}


def model_to_yaml(m: ModelInfo) -> Dict[str, Any]:
    """The crane.yaml ``models[]`` entry for a (priced) model."""
    if not m.priced:
        raise ValueError(f"{m.ref} has no price; crane refuses unpriced models")
    d: Dict[str, Any] = {"id": m.id, "input_per_mtok": _clean_num(m.input_per_mtok),
                         "output_per_mtok": _clean_num(m.output_per_mtok), "currency": m.currency or "USD"}
    if m.context:
        d["context"] = int(m.context)
    if m.vision is not None:
        d["vision"] = bool(m.vision)
    if m.json_mode is not None:
        d["json_mode"] = bool(m.json_mode)
    return d


def _clean_num(v: float):
    return int(v) if float(v).is_integer() else float(v)


def models_from_yaml(p: Dict[str, Any]) -> List[ModelInfo]:
    out = []
    for e in p.get("models") or []:
        if not isinstance(e, dict) or "id" not in e:
            continue
        m = ModelInfo(id=str(e["id"]), provider=p.get("id"), source="crane.yaml",
                      input_per_mtok=_num(e.get("input_per_mtok")), output_per_mtok=_num(e.get("output_per_mtok")),
                      currency=e.get("currency"), context=_pos_int(e.get("context")),
                      vision=e.get("vision") if isinstance(e.get("vision"), bool) else None,
                      json_mode=e.get("json_mode") if isinstance(e.get("json_mode"), bool) else None,
                      local=is_local_url(str(p.get("base_url", ""))))
        _finish(m)
        if m.kind is None:
            m.kind = "chat"  # the user listed it as a model to call
            m.embedding = False
        out.append(m)
    return out


def format_table(models: List[ModelInfo]) -> str:
    rows = [("#", "model", "kind", "context", "price in/out per Mtok", "vision", "json", "size", "metadata from")]
    for i, m in enumerate(models, 1):
        price = "-" if not m.priced else f"{m.input_per_mtok:g}/{m.output_per_mtok:g} {m.currency or ''}".strip()
        if m.price_source:
            price += " (hint)"
        rows.append((str(i), m.id, (m.kind or "?") + ("*" if "kind" in m.guesses else ""),
                     str(m.context) if m.context else "?", price,
                     {True: "yes", False: "no", None: "?"}[m.vision],
                     {True: "yes", False: "no", None: "?"}[m.json_mode],
                     (f"{m.params_b:g}B" + ("*" if "params_b" in m.guesses else "")) if m.params_b else "?",
                     m.source))
    w = [min(max(len(r[i]) for r in rows), 48) for i in range(len(rows[0]))]
    lines = ["  ".join(c[:48].ljust(w[i]) for i, c in enumerate(r)).rstrip() for r in rows]
    lines.append("(* = guessed from the name; '?' = unknown; (hint) = price from the hints table)")
    return "\n".join(lines)


# --------------------------------------------------------------------------------------
# CLI: crane provider ...
# --------------------------------------------------------------------------------------

def _out(msg: str = "") -> None:
    print(msg)


def _load_cfg(path: str) -> Dict[str, Any]:
    try:
        from crane_cli import wizard
    except ImportError:  # pragma: no cover
        import wizard  # type: ignore
    cfg = wizard.load_config(path)
    if cfg is None:
        raise SystemExit(f"{path} not found: run './crane setup' first")
    return cfg


def _save_cfg(path: str, cfg: Dict[str, Any]) -> None:
    try:
        from crane_cli import wizard
    except ImportError:  # pragma: no cover
        import wizard  # type: ignore
    wizard.save_config(path, cfg)


def _key_for(p: Dict[str, Any], base_dir: str) -> Optional[str]:
    kf = p.get("key_file")
    if not kf:
        return None
    path = kf if os.path.isabs(kf) else os.path.join(base_dir, kf)
    return read_key(path)


def _cli_models(args) -> Tuple[List[ModelInfo], Optional[str]]:
    key = read_key(args.key_file) if args.key_file else None
    models = list_models(args.base_url, args.wire, key, timeout=args.timeout)
    for m in models:
        m.provider = args.id
    h = _hints.Hints.empty() if args.no_hints else _hints.load(local_dir=os.getcwd())
    apply_hints(models, h, host_of(args.base_url))
    return models, key


def _parse_prices(items: Optional[List[str]]) -> Dict[str, Tuple[float, float, str]]:
    out = {}
    for it in items or []:
        mid, _, val = it.rpartition("=")
        parts = val.split("/")
        if not mid or len(parts) not in (2, 3):
            raise SystemExit(f"--price expects MODEL=IN/OUT[/CURRENCY], got {it!r}")
        out[mid] = (float(parts[0]), float(parts[1]), parts[2].upper() if len(parts) == 3 else "USD")
    return out


def _apply_cli_prices(models: List[ModelInfo], args) -> None:
    prices = _parse_prices(getattr(args, "price", None))
    for m in models:
        if m.id in prices:
            m.input_per_mtok, m.output_per_mtok, m.currency = prices[m.id]
            m.price_source = "--price"
        elif getattr(args, "assume_free", False) and not m.priced:
            m.input_per_mtok = m.output_per_mtok = 0.0
            m.currency = "USD"
            m.price_source = "--assume-free"


def main(argv: Optional[List[str]] = None) -> int:
    argv = list(sys.argv[1:] if argv is None else argv)
    if argv and argv[0] == "provider":
        argv = argv[1:]
    ap = argparse.ArgumentParser(prog="crane provider", description="Connect and inspect model providers.")
    sub = ap.add_subparsers(dest="cmd")
    sub.add_parser("list-presets", help="show the provider templates")

    def endpoint_args(p, need_url=True):
        p.add_argument("--base-url", required=need_url, help="API base URL, without /chat/completions")
        p.add_argument("--wire", default="openai", choices=WIRES)
        p.add_argument("--key-file", help="file holding the API key (never pass a key on the command line)")
        p.add_argument("--id", default="p", help="provider id used in model references")
        p.add_argument("--timeout", type=float, default=20.0)
        p.add_argument("--no-hints", action="store_true", help="ignore the hints table")

    p = sub.add_parser("probe", help="list an endpoint's models with normalised metadata")
    endpoint_args(p)
    p.add_argument("--json", action="store_true")
    p.add_argument("--chat", metavar="MODEL", help="also run the live chat/JSON probe on MODEL")
    p.add_argument("--vision", metavar="MODEL", help="also run the vision probe on MODEL")
    p = sub.add_parser("suggest", help="suggest a model for every role, with reasons")
    endpoint_args(p)
    p.add_argument("--price", action="append", metavar="MODEL=IN/OUT[/CUR]", help="set a price per Mtok")
    p.add_argument("--assume-free", action="store_true", help="price every unpriced model at 0 (local servers)")
    p.add_argument("--json", action="store_true")
    p = sub.add_parser("add", help="add a provider to crane.yaml")
    p.add_argument("--id", required=True)
    p.add_argument("--preset", help="start from a preset (see list-presets)")
    p.add_argument("--base-url")
    p.add_argument("--wire", choices=WIRES)
    p.add_argument("--key-file", help="copied to secrets/<id>.key, mode 0600")
    p.add_argument("--models", help="comma-separated model ids to keep (default: all chat models, if 12 or fewer)")
    p.add_argument("--price", action="append", metavar="MODEL=IN/OUT[/CUR]")
    p.add_argument("--assume-free", action="store_true", help="price unpriced models at 0 (local servers)")
    p.add_argument("--timeout", type=float, default=20.0)
    p.add_argument("--config", default="crane.yaml")
    p = sub.add_parser("remove", help="remove a provider from crane.yaml")
    p.add_argument("id")
    p.add_argument("--config", default="crane.yaml")
    p = sub.add_parser("test", help="check every provider (or one): listing, then a live probe of its role models")
    p.add_argument("id", nargs="?")
    p.add_argument("--config", default="crane.yaml")
    p.add_argument("--timeout", type=float, default=90.0)
    args = ap.parse_args(argv)
    try:
        return _dispatch(ap, args)
    except ProviderError as exc:
        _out(f"error ({exc.kind}): {exc.args[0]}")
        return 2
    except (OSError, ValueError) as exc:
        _out(f"error: {type(exc).__name__}: {exc}")
        return 2


def _dispatch(ap, args) -> int:
    if args.cmd == "list-presets":
        for p in PRESETS:
            _out(f"{p['name']:<11} {p['wire']:<9} {p['base_url']}")
            _out(f"{'':<11} {'key required' if p['needs_key'] else 'no key needed'}"
                 + (f"; get one at {p['key_url_hint']}" if p["key_url_hint"] else ""))
            _out(f"{'':<11} {p['notes']}")
        return 0
    if args.cmd == "probe":
        models, key = _cli_models(args)
        results = []
        if args.chat:
            results.append(probe_chat(args.base_url, args.wire, key, args.chat, timeout=max(args.timeout, 60)))
        if args.vision:
            results.append(probe_vision(args.base_url, args.wire, key, args.vision, timeout=max(args.timeout, 60)))
        if args.json:
            _out(json.dumps({"models": [asdict(m) for m in models], "probes": [asdict(r) for r in results]}, indent=1))
        else:
            _out(format_table(models))
            for r in results:
                _out(_probe_text(r))
        return 0
    if args.cmd == "suggest":
        models, _ = _cli_models(args)
        _apply_cli_prices(models, args)
        s = suggest_roles(models)
        if args.json:
            _out(json.dumps({"roles": s.roles(), "picks": {k: asdict(v) for k, v in s.picks.items()},
                             "audit": [asdict(p) for p in s.audit], "notes": s.notes,
                             "needs_price": s.needs_price, "excluded": s.excluded}, indent=1))
        else:
            _out(s.as_text())
            if s.needs_price:
                _out("Give these a price with --price MODEL=IN/OUT, or --assume-free for a local server.")
        return 0
    if args.cmd == "add":
        return _cmd_add(args)
    if args.cmd == "remove":
        return _cmd_remove(args)
    if args.cmd == "test":
        return _cmd_test(args)
    ap.print_help()
    return 1


def _probe_text(r: ProbeResult) -> str:
    if r.error_kind:
        return f"probe {r.model}: FAILED ({r.error_kind}) {r.error}"
    head = f"probe {r.model}: {'PASS' if r.ok else 'FAIL'}"
    if r.latency_ms is not None:
        head += f", {r.latency_ms} ms"
    if r.vision_ok is not None:
        head += f", vision {'ok' if r.vision_ok else 'no'}"
    else:
        head += f", completion {'ok' if r.chat_ok else 'no'}, usage {'ok' if r.usage_ok else 'missing'}, " \
                f"JSON step {'ok' if r.json_ok else 'no'}"
        if r.json_mode is not None:
            head += f", json_mode {'yes' if r.json_mode else 'no'}"
    return head + "".join("\n    " + d for d in r.detail)


def store_key(base_dir: str, provider_id: str, key: str) -> str:
    """Write a key to secrets/<id>.key (mode 0600, dir 0700) atomically; return the
    relative path for crane.yaml."""
    sdir = os.path.join(base_dir, "secrets")
    os.makedirs(sdir, mode=0o700, exist_ok=True)
    os.chmod(sdir, 0o700)
    rel = os.path.join("secrets", f"{provider_id}.key")
    path = os.path.join(base_dir, rel)
    tmp = path + ".tmp"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(key.strip() + "\n")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)
    return rel


def _cmd_add(args) -> int:
    base_dir = os.path.dirname(os.path.abspath(args.config))
    cfg = _load_cfg(args.config)
    if not PROVIDER_ID_RX.match(args.id) or args.id in RESERVED_IDS:
        _out(f"error: provider id {args.id!r} must match {PROVIDER_ID_RX.pattern} and not be gateway/default")
        return 2
    if any(p.get("id") == args.id for p in cfg.get("providers") or []):
        _out(f"error: provider {args.id!r} already exists; remove it first or pick another id")
        return 2
    pre = preset(args.preset) if args.preset else None
    if args.preset and not pre:
        _out(f"error: no preset {args.preset!r}; see 'crane provider list-presets'")
        return 2
    base_url = args.base_url or (pre or {}).get("base_url")
    wire = args.wire or (pre or {}).get("wire") or "openai"
    if not base_url:
        _out("error: give --base-url or --preset")
        return 2
    key_rel = None
    key = None
    if args.key_file:
        key = read_key(args.key_file)
        if not key:
            _out("error: the key file is empty")
            return 2
        key_rel = store_key(base_dir, args.id, key)
    models = list_models(base_url, wire, key, timeout=args.timeout)
    for m in models:
        m.provider = args.id
    apply_hints(models, _hints.load(local_dir=base_dir), host_of(base_url))
    _apply_cli_prices(models, args)
    if args.models:
        want = [x.strip() for x in args.models.split(",") if x.strip()]
        have = {m.id: m for m in models}
        missing = [w for w in want if w not in have]
        if missing:
            _out("error: not in the listing: " + ", ".join(missing))
            return 2
        chosen = [have[w] for w in want]
    else:
        chosen = [m for m in models if m.kind in (None, "chat")]
        if len(chosen) > 12:
            _out(f"{len(chosen)} chat models listed; choose with --models a,b,c. First 30:")
            _out(format_table(chosen[:30]))
            return 2
    unpriced = [m.id for m in chosen if not m.priced]
    if unpriced:
        _out("error: no price known for: " + ", ".join(unpriced) + ". crane refuses a model it cannot price "
             "(its budget could not be enforced). Use --price MODEL=IN/OUT per million tokens, or "
             "--assume-free for a local server.")
        return 2
    for m in chosen:
        if m.price_source and m.price_source not in ("--price", "--assume-free"):
            _out(f"price for {m.id} taken from {m.price_source}: {_price_txt(m)} (edit crane.yaml to change)")
    cfg.setdefault("providers", []).append({"id": args.id, "wire": wire, "base_url": base_url.rstrip("/"),
                                            "key_file": key_rel, "models": [model_to_yaml(m) for m in chosen]})
    _save_cfg(args.config, cfg)
    _out(f"added provider {args.id} with {len(chosen)} model(s) to {args.config}. Roles are unchanged: "
         "run './crane setup' to revisit them.")
    return 0


def _cmd_remove(args) -> int:
    cfg = _load_cfg(args.config)
    provs = cfg.get("providers") or []
    if not any(p.get("id") == args.id for p in provs):
        _out(f"error: no provider {args.id!r} in {args.config}")
        return 2
    cfg["providers"] = [p for p in provs if p.get("id") != args.id]
    roles = cfg.get("roles") or {}
    cleared = []
    for r, v in list(roles.items()):
        if isinstance(v, str) and v.split("/", 1)[0] == args.id:
            roles[r] = None
            cleared.append(r)
        elif isinstance(v, list):
            kept = [x for x in v if not (isinstance(x, str) and x.split("/", 1)[0] == args.id)]
            if len(kept) != len(v):
                roles[r] = kept
                cleared.append(r)
    _save_cfg(args.config, cfg)
    _out(f"removed provider {args.id}." + (f" Cleared roles: {', '.join(cleared)}." if cleared else ""))
    if "workhorse" in cleared:
        _out("roles.workhorse is now empty: crane cannot start until you set it (./crane setup).")
    return 0


def _cmd_test(args) -> int:
    base_dir = os.path.dirname(os.path.abspath(args.config))
    cfg = _load_cfg(args.config)
    provs = [p for p in cfg.get("providers") or [] if not args.id or p.get("id") == args.id]
    if not provs:
        _out("no matching provider in " + args.config)
        return 2
    roles = cfg.get("roles") or {}
    refs = set()
    for v in roles.values():
        for x in (v if isinstance(v, list) else [v]):
            if isinstance(x, str):
                refs.add(x)
    bad = 0
    for p in provs:
        pid = p.get("id")
        try:
            key = _key_for(p, base_dir)
        except OSError as exc:
            _out(f"[{pid}] cannot read key file: {type(exc).__name__}")
            bad += 1
            continue
        try:
            listed = {m.id for m in list_models(p["base_url"], p.get("wire", "openai"), key,
                                                timeout=min(args.timeout, 20), enrich=False)}
            _out(f"[{pid}] listing ok: {len(listed)} model(s)")
        except ProviderError as exc:
            _out(f"[{pid}] listing FAILED ({exc.kind}): {exc.args[0]}")
            bad += 1
            continue
        mine = [x.split("/", 1)[1] for x in sorted(refs) if x.split("/", 1)[0] == pid]
        if not mine:
            mine = [m.get("id") for m in (p.get("models") or [])[:1]]
        for mid in mine:
            if mid not in listed:
                _out(f"[{pid}] {mid}: not in the endpoint's listing (renamed or not loaded?)")
            r = probe_chat(p["base_url"], p.get("wire", "openai"), key, mid, timeout=args.timeout)
            _out(f"[{pid}] " + _probe_text(r))
            bad += 0 if r.ok else 1
    return 0 if bad == 0 else 1


if __name__ == "__main__":
    sys.exit(main())
