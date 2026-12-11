# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""crane.yaml: schema, defaults, loading, validation and role resolution.

`load(path)` returns the user's file merged over `DEFAULTS`. `validate(cfg)` returns a
list of human-readable problems (empty means valid). `resolve_roles(cfg)` applies the
role fallbacks, and `autonomy_env(cfg)` turns the autonomy preset plus overrides into
the environment switches the node reads.
"""

from __future__ import annotations

import copy
import os
import re
from decimal import Decimal, InvalidOperation
from typing import Any, Dict, List, Optional, Tuple
from urllib.parse import urlsplit

DEFAULTS: Dict[str, Any] = {
    "version": 1,
    "providers": [],
    "roles": {
        "workhorse": None,
        "stronger": None,
        "escalation": None,
        "small": None,
        "vision": None,
        "audit": [],
    },
    "budget": {
        "mode": "enforce",
        "monthly_usd": 20,
        "hourly_burn_usd": 2,
        "calls_per_2h": 1500,
    },
    "autonomy": {"preset": "guided", "overrides": {}},
    "egress": {"extra_domains": [], "gateway_calls_per_day": 5000},
    "sandbox": {"code_act": True, "require_fence": True},
    "channels": {
        "http_port": 4001,
        "engineer": {"enabled": False},
        "mcp": {"enabled": False},
        "telegram": {"enabled": False, "token_file": None, "operator_ids": []},
    },
    "memory": {"lessons": True},
    "identity": {"name": "crane", "concierge_name": "Concierge"},
}

PROVIDER_ID_RE = re.compile(r"^[a-z][a-z0-9_]{0,30}$")
RESERVED_PROVIDER_IDS = frozenset({"gateway", "default"})
WIRES = ("openai", "anthropic")
CURRENCIES = ("USD", "EUR")
BUDGET_MODES = ("enforce", "alert", "observe")
SINGLE_ROLES = ("workhorse", "stronger", "escalation", "small", "vision")
ROLE_NAMES = SINGLE_ROLES + ("audit",)
PROVIDER_KEYS = frozenset({"id", "wire", "base_url", "key_file", "models", "max_tokens_param"})
MAX_TOKENS_PARAMS = ("max_tokens", "max_completion_tokens")
MODEL_KEYS = frozenset(
    {"id", "input_per_mtok", "output_per_mtok", "currency", "context", "vision", "json_mode"}
)
# A secret file named in crane.yaml must sit directly in secrets/: that directory is
# what the gateway mounts (at /secrets), so any other path would not exist there.
SECRET_PATH_RE = re.compile(r"^secrets/[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
DOMAIN_RE = re.compile(r"^\.?(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z][a-z0-9-]{0,62}$")

# Contract table of autonomy switches: (env var, observe, guided, full, what it gates).
# None means "not set": the node keeps its built-in default. "" means set to empty.
AUTONOMY_SWITCHES: List[Tuple[str, Optional[str], Optional[str], Optional[str], str]] = [
    ("CRANE_EVOLUTION_MODE", "observe", "enact", "enact",
     "whether a self-change that passed its door is carried out, or only recorded"),
    ("CRANE_EVOLUTION_DOORS_OBSERVE", None, "soul,form,experiment,code,spawn", "code,spawn",
     "doors held to record-only while the mode is enact"),
    ("CRANE_TRACE_ACTIVATION_KINDS", "", "all", "all",
     "whether an open need wakes an actor to answer it"),
    ("CRANE_TRACE_TRIAGE_ANIMATION", "observe", "enact", "enact",
     "whether a capability gap launches a triage job"),
    ("CRANE_TRACE_ENACT_SEARCH_TIERS", "false", "true", "true",
     "whether a need may wake an actor found by search"),
    ("CRANE_GAP_NOTICE_MODE", "observe", "enact", "enact",
     "whether a detected gap becomes a need"),
    ("CRANE_AUDIT_FOLLOWUP_MODE", "observe", "enact", "enact",
     "whether audit recommendations become needs"),
    ("CRANE_SPAWN_TRIAGE_MODE", "observe", "enact", "enact",
     "whether capability gaps are triaged by the triage actor"),
    ("CRANE_CURIOSITY_MODE", "observe", "active", "active",
     "the self-investigation loop (two windows a day)"),
    ("CRANE_AUDITOR_SCHEDULE", "on", "on", "on",
     "the audit committee's daily docket review and weekly review"),
    ("CRANE_ORCHESTRATOR_WATCH_MODE", "off", "off", "observe",
     "the periodic watch seat (records what it would do)"),
    ("CRANE_CODE_JUDGE_MODE", "off", "off", "observe",
     "judge job per filed code proposal"),
    ("CRANE_WAKE_MODE", "enact", "enact", "enact",
     "waking an idle actor to cast its vote"),
    ("CRANE_REQUEST_HISTORY_MODE", "off", "off", "off",
     "the 'how this went before' note"),
]

AUTONOMY_PRESET_NAMES = ("observe", "guided", "full")
AUTONOMY_PRESETS: Dict[str, Dict[str, Optional[str]]] = {
    name: {row[0]: row[1 + i] for row in AUTONOMY_SWITCHES}
    for i, name in enumerate(AUTONOMY_PRESET_NAMES)
}
AUTONOMY_SWITCH_NAMES = frozenset(row[0] for row in AUTONOMY_SWITCHES)


class ConfigError(Exception):
    """crane.yaml could not be read or parsed (as opposed to: parsed but invalid)."""


def _merge(base: Any, over: Any) -> Any:
    """Deep-merge `over` onto `base`: dicts merge key by key; anything else replaces."""
    if isinstance(base, dict) and isinstance(over, dict):
        out = copy.deepcopy(base)
        for k, v in over.items():
            out[k] = _merge(base[k], v) if k in base else copy.deepcopy(v)
        return out
    return copy.deepcopy(over)


def with_defaults(raw: Dict[str, Any]) -> Dict[str, Any]:
    """Return `raw` merged over DEFAULTS (a value of the wrong type is kept for validate)."""
    return _merge(DEFAULTS, raw)


def load(path: str) -> Dict[str, Any]:
    """Read crane.yaml with yaml.safe_load and merge it over DEFAULTS.

    Raises ConfigError when the file is missing, unreadable, not YAML, or not a mapping.
    """
    try:
        import yaml  # PyYAML; present in the tools image
    except ImportError as e:  # pragma: no cover - depends on the environment
        raise ConfigError("PyYAML is not installed (the tools image has it: run via ./crane)") from e
    try:
        with open(path, "r", encoding="utf-8") as fh:
            raw = yaml.safe_load(fh)
    except FileNotFoundError as e:
        raise ConfigError(f"{path} not found (run ./crane setup to create it)") from e
    except OSError as e:
        raise ConfigError(f"{path}: cannot read: {e.strerror}") from e
    except yaml.YAMLError as e:
        raise ConfigError(f"{path}: not valid YAML: {e}") from e
    if raw is None:
        raw = {}
    if not isinstance(raw, dict):
        raise ConfigError(f"{path}: the top level must be a mapping of keys")
    return with_defaults(raw)


# ── helpers ───────────────────────────────────────────────────────────────────


def _is_number(v: Any) -> bool:
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def to_decimal_string(v: Any) -> str:
    """Render a price or amount as a plain decimal string ("0", "2", "0.15")."""
    try:
        d = Decimal(str(v))
    except InvalidOperation as e:
        raise ValueError(f"not a number: {v!r}") from e
    if d == d.to_integral_value():
        return str(int(d))
    return format(d.normalize(), "f")


def _price_ok(v: Any) -> bool:
    if isinstance(v, bool):
        return False
    if _is_number(v):
        return v >= 0 and v == v and v != float("inf")
    if isinstance(v, str):
        try:
            d = Decimal(v.strip())
        except InvalidOperation:
            return False
        return d.is_finite() and d >= 0
    return False


def split_ref(ref: str) -> Tuple[str, str]:
    """Split "<provider-id>/<model-id>" on the FIRST slash (model ids may contain / and :)."""
    if not isinstance(ref, str) or "/" not in ref:
        raise ValueError(f"{ref!r} is not of the form <provider-id>/<model-id>")
    provider, model = ref.split("/", 1)
    if not provider or not model:
        raise ValueError(f"{ref!r} is not of the form <provider-id>/<model-id>")
    return provider, model


def _model_index(cfg: Dict[str, Any]) -> Dict[Tuple[str, str], Dict[str, Any]]:
    index: Dict[Tuple[str, str], Dict[str, Any]] = {}
    for p in cfg.get("providers") or []:
        if not isinstance(p, dict) or not isinstance(p.get("id"), str):
            continue
        for m in p.get("models") or []:
            if isinstance(m, dict) and isinstance(m.get("id"), str):
                index[(p["id"], m["id"])] = m
    return index


def _check_secret_path(where: str, value: Any, check_files: bool, base_dir: str,
                       problems: List[str]) -> None:
    if value is None:
        return
    if not isinstance(value, str) or not SECRET_PATH_RE.match(value) or ".." in value:
        problems.append(f"{where}: must be a file directly inside secrets/, e.g. secrets/name.key "
                        f"(got {value!r})")
        return
    if check_files and not os.path.isfile(os.path.join(base_dir, value)):
        problems.append(f"{where}: {value} does not exist")


def _check_known_keys(where: str, section: Any, allowed, problems: List[str]) -> None:
    if isinstance(section, dict):
        for k in section:
            if k not in allowed:
                problems.append(f"{where}: unknown key {k!r}")


def _check_bool(where: str, v: Any, problems: List[str]) -> None:
    if not isinstance(v, bool):
        problems.append(f"{where}: must be true or false (got {v!r})")


# ── validation ────────────────────────────────────────────────────────────────


def validate(cfg: Dict[str, Any], check_files: bool = False,
             base_dir: Optional[str] = None) -> List[str]:
    """Return a list of human-readable problems with `cfg` (empty list = valid).

    `cfg` is the merged config from load(). With check_files=True, every key_file /
    token_file must exist, relative to `base_dir` (default: the current directory).
    """
    problems: List[str] = []
    base_dir = base_dir or os.getcwd()
    if not isinstance(cfg, dict):
        return ["the configuration must be a mapping"]

    for k in cfg:
        if k not in DEFAULTS:
            problems.append(f"unknown top-level key {k!r}")
    if cfg.get("version") != 1:
        problems.append(f"version: must be 1 (got {cfg.get('version')!r})")

    # providers
    providers = cfg.get("providers")
    seen_ids = set()
    if not isinstance(providers, list) or not providers:
        problems.append("providers: at least one provider is required")
        providers = providers if isinstance(providers, list) else []
    for i, p in enumerate(providers):
        where = f"providers[{i}]"
        if not isinstance(p, dict):
            problems.append(f"{where}: must be a mapping")
            continue
        pid = p.get("id")
        if isinstance(pid, str):
            where = f"providers[{pid}]"
        _check_known_keys(where, p, PROVIDER_KEYS, problems)
        if not isinstance(pid, str) or not PROVIDER_ID_RE.match(pid):
            problems.append(f"{where}: id must match ^[a-z][a-z0-9_]{{0,30}}$ (got {pid!r})")
        elif pid in RESERVED_PROVIDER_IDS:
            problems.append(f"{where}: id {pid!r} is reserved")
        elif pid in seen_ids:
            problems.append(f"{where}: duplicate provider id {pid!r}")
        else:
            seen_ids.add(pid)
        if p.get("wire") not in WIRES:
            problems.append(f"{where}: wire must be one of {', '.join(WIRES)} (got {p.get('wire')!r})")
        _check_base_url(where, p.get("base_url"), problems)
        _check_secret_path(f"{where}.key_file", p.get("key_file"), check_files, base_dir, problems)
        mtp = p.get("max_tokens_param")
        if mtp is not None and mtp not in MAX_TOKENS_PARAMS:
            problems.append(f"{where}: max_tokens_param must be one of "
                            f"{', '.join(MAX_TOKENS_PARAMS)} (got {mtp!r})")
        models = p.get("models")
        if not isinstance(models, list) or not models:
            problems.append(f"{where}: models must list at least one model")
            continue
        seen_models = set()
        for j, m in enumerate(models):
            mwhere = f"{where}.models[{j}]"
            if not isinstance(m, dict):
                problems.append(f"{mwhere}: must be a mapping")
                continue
            mid = m.get("id")
            if isinstance(mid, str):
                mwhere = f"{where}.models[{mid}]"
            _check_known_keys(mwhere, m, MODEL_KEYS, problems)
            if not isinstance(mid, str) or not mid.strip() or any(c.isspace() for c in mid):
                problems.append(f"{mwhere}: id must be a non-empty string without spaces")
            elif mid in seen_models:
                problems.append(f"{mwhere}: duplicate model id")
            else:
                seen_models.add(mid)
            for key in ("input_per_mtok", "output_per_mtok"):
                if key not in m or not _price_ok(m.get(key)):
                    problems.append(f"{mwhere}: {key} must be a number >= 0 "
                                    "(crane refuses to call a model it cannot price)")
            if m.get("currency") not in CURRENCIES:
                problems.append(f"{mwhere}: currency must be one of {', '.join(CURRENCIES)}")
            ctx = m.get("context")
            if ctx is not None and (not isinstance(ctx, int) or isinstance(ctx, bool) or ctx <= 0):
                problems.append(f"{mwhere}: context must be a positive integer or absent")
            for key in ("vision", "json_mode"):
                if key in m and m[key] is not None:
                    _check_bool(f"{mwhere}.{key}", m[key], problems)

    # roles
    index = _model_index(cfg)
    roles = cfg.get("roles")
    if not isinstance(roles, dict):
        problems.append("roles: must be a mapping")
        roles = {}
    _check_known_keys("roles", roles, ROLE_NAMES, problems)

    def check_ref(where: str, ref: Any) -> Optional[Dict[str, Any]]:
        try:
            key = split_ref(ref)
        except ValueError as e:
            problems.append(f"{where}: {e}")
            return None
        if key not in index:
            problems.append(f"{where}: {ref!r} names no configured provider/model")
            return None
        return index[key]

    if not roles.get("workhorse"):
        problems.append("roles.workhorse: required")
    for role in SINGLE_ROLES:
        ref = roles.get(role)
        if ref is None:
            continue
        model = check_ref(f"roles.{role}", ref)
        if role == "vision" and model is not None and model.get("vision") is not True:
            problems.append(f"roles.vision: {ref!r} is not marked vision: true")
    audit = roles.get("audit")
    if audit is None:
        audit = []
    if not isinstance(audit, list):
        problems.append("roles.audit: must be a list ([] means 3 x stronger)")
    else:
        for k, ref in enumerate(audit):
            check_ref(f"roles.audit[{k}]", ref)

    # budget
    budget = cfg.get("budget")
    if isinstance(budget, dict):
        _check_known_keys("budget", budget, DEFAULTS["budget"], problems)
        if budget.get("mode") not in BUDGET_MODES:
            problems.append(f"budget.mode: must be one of {', '.join(BUDGET_MODES)}")
        for key in ("monthly_usd", "hourly_burn_usd"):
            v = budget.get(key)
            if not _price_ok(v) or Decimal(str(v).strip()) <= 0:
                problems.append(f"budget.{key}: must be a number > 0")
        v = budget.get("calls_per_2h")
        if not isinstance(v, int) or isinstance(v, bool) or v <= 0:
            problems.append("budget.calls_per_2h: must be an integer > 0")
    else:
        problems.append("budget: must be a mapping")

    # autonomy
    autonomy = cfg.get("autonomy")
    if isinstance(autonomy, dict):
        _check_known_keys("autonomy", autonomy, DEFAULTS["autonomy"], problems)
        if autonomy.get("preset") not in AUTONOMY_PRESET_NAMES:
            problems.append(f"autonomy.preset: must be one of {', '.join(AUTONOMY_PRESET_NAMES)}")
        overrides = autonomy.get("overrides")
        if overrides is None:
            overrides = {}
        if not isinstance(overrides, dict):
            problems.append("autonomy.overrides: must be a mapping")
        else:
            for k, v in overrides.items():
                if k not in AUTONOMY_SWITCH_NAMES:
                    problems.append(f"autonomy.overrides: {k!r} is not an autonomy switch")
                elif v is not None and not isinstance(v, (str, int, float, bool)):
                    problems.append(f"autonomy.overrides.{k}: must be a plain value")
                elif isinstance(v, str) and ("\n" in v or "\r" in v):
                    problems.append(f"autonomy.overrides.{k}: must be one line")
    else:
        problems.append("autonomy: must be a mapping")

    # egress
    egress = cfg.get("egress")
    if isinstance(egress, dict):
        _check_known_keys("egress", egress, DEFAULTS["egress"], problems)
        domains = egress.get("extra_domains")
        if domains is None:
            domains = []
        if not isinstance(domains, list):
            problems.append("egress.extra_domains: must be a list of host names")
        else:
            for d in domains:
                if not isinstance(d, str) or not DOMAIN_RE.match(d):
                    problems.append(f"egress.extra_domains: {d!r} is not a lowercase host name "
                                    "(exact host, or .suffix for its subdomains)")
        v = egress.get("gateway_calls_per_day")
        if not isinstance(v, int) or isinstance(v, bool) or v <= 0:
            problems.append("egress.gateway_calls_per_day: must be an integer > 0")
    else:
        problems.append("egress: must be a mapping")

    # sandbox, memory
    for section, keys in (("sandbox", ("code_act", "require_fence")), ("memory", ("lessons",))):
        sec = cfg.get(section)
        if not isinstance(sec, dict):
            problems.append(f"{section}: must be a mapping")
            continue
        _check_known_keys(section, sec, DEFAULTS[section], problems)
        for k in keys:
            _check_bool(f"{section}.{k}", sec.get(k), problems)

    # channels
    ch = cfg.get("channels")
    if isinstance(ch, dict):
        _check_known_keys("channels", ch, DEFAULTS["channels"], problems)
        port = ch.get("http_port")
        if not isinstance(port, int) or isinstance(port, bool) or not 1 <= port <= 65535:
            problems.append("channels.http_port: must be a port number 1-65535")
        for name in ("engineer", "mcp"):
            sub = ch.get(name)
            if not isinstance(sub, dict):
                problems.append(f"channels.{name}: must be a mapping like {{enabled: false}}")
                continue
            _check_known_keys(f"channels.{name}", sub, ("enabled",), problems)
            _check_bool(f"channels.{name}.enabled", sub.get("enabled"), problems)
        bot = ch.get("telegram")
        if not isinstance(bot, dict):
            problems.append("channels.telegram: must be a mapping")
        else:
            _check_known_keys("channels.telegram", bot, DEFAULTS["channels"]["telegram"], problems)
            _check_bool("channels.telegram.enabled", bot.get("enabled"), problems)
            if bot.get("enabled") is True:
                if not bot.get("token_file"):
                    problems.append("channels.telegram.token_file: required when enabled")
                _check_secret_path("channels.telegram.token_file", bot.get("token_file"),
                                   check_files, base_dir, problems)
                ids = bot.get("operator_ids") or []
                if not isinstance(ids, list) or not ids or not all(
                        (isinstance(x, int) and not isinstance(x, bool))
                        or (isinstance(x, str) and re.fullmatch(r"-?\d{1,20}", x)) for x in ids):
                    problems.append("channels.telegram.operator_ids: list at least one numeric "
                                    "user id when enabled")
    else:
        problems.append("channels: must be a mapping")

    # identity
    ident = cfg.get("identity")
    if isinstance(ident, dict):
        _check_known_keys("identity", ident, DEFAULTS["identity"], problems)
        for k in ("name", "concierge_name"):
            v = ident.get(k)
            if not isinstance(v, str) or not v.strip() or "\n" in v:
                problems.append(f"identity.{k}: must be a non-empty one-line string")
    else:
        problems.append("identity: must be a mapping")

    return problems


def _check_base_url(where: str, url: Any, problems: List[str]) -> None:
    if not isinstance(url, str) or not url:
        problems.append(f"{where}: base_url is required")
        return
    try:
        parts = urlsplit(url)
        _ = parts.port  # raises on a malformed port
    except ValueError:
        problems.append(f"{where}: base_url {url!r} is not a valid URL")
        return
    if parts.scheme not in ("http", "https") or not parts.hostname:
        problems.append(f"{where}: base_url must start with http:// or https:// and name a host")
        return
    if parts.username or parts.password:
        problems.append(f"{where}: base_url must not carry credentials; use key_file")
    if parts.query or parts.fragment:
        problems.append(f"{where}: base_url must not have a query or fragment")
    if any(c.isspace() for c in url):
        problems.append(f"{where}: base_url must not contain spaces")
    path = parts.path.rstrip("/")
    for suffix in ("/chat/completions", "/completions", "/messages"):
        if path.endswith(suffix):
            problems.append(f"{where}: base_url must stop before {suffix} "
                            "(crane appends it); e.g. https://host/v1")
            break


# ── derived views ─────────────────────────────────────────────────────────────


def _ref_obj(ref: str) -> Dict[str, str]:
    provider, model = split_ref(ref)
    return {"provider": provider, "model": model}


def resolve_roles(cfg: Dict[str, Any]) -> Dict[str, List[Dict[str, str]]]:
    """Apply the role fallbacks and return role -> [{"provider", "model"}, ...].

    stronger -> workhorse, escalation -> stronger, small -> workhorse,
    audit [] -> 3 x stronger, vision unset -> [] (image input is refused).
    Assumes validate(cfg) found no problems.
    """
    roles = cfg.get("roles") or {}
    workhorse = roles["workhorse"]
    stronger = roles.get("stronger") or workhorse
    escalation = roles.get("escalation") or stronger
    small = roles.get("small") or workhorse
    vision = roles.get("vision")
    audit = list(roles.get("audit") or []) or [stronger] * 3
    return {
        "workhorse": [_ref_obj(workhorse)],
        "stronger": [_ref_obj(stronger)],
        "escalation": [_ref_obj(escalation)],
        "small": [_ref_obj(small)],
        "vision": [_ref_obj(vision)] if vision else [],
        "audit": [_ref_obj(r) for r in audit],
    }


def _env_value(v: Any) -> str:
    if isinstance(v, bool):
        return "true" if v else "false"
    return str(v)


def autonomy_env(cfg: Dict[str, Any]) -> Dict[str, str]:
    """Return the autonomy switches for the preset, with autonomy.overrides applied last.

    A switch whose table value is "not set" is omitted. An override of null removes it.
    Insertion order: the table's order, then overrides that were not in the preset.
    """
    autonomy = cfg.get("autonomy") or {}
    preset = AUTONOMY_PRESETS[autonomy.get("preset") or "guided"]
    env: Dict[str, str] = {k: v for k, v in preset.items() if v is not None}
    for k, v in (autonomy.get("overrides") or {}).items():
        env.pop(k, None)
        if v is not None:
            env[k] = _env_value(v)
    return env
