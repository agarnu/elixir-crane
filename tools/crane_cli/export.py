# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""crane.yaml -> runtime/config.json, runtime/gateway.json, runtime/crane.env.

Run by `./crane up` (and `./crane export`). The generated files are never edited by
hand: change crane.yaml and export again. Output is deterministic, so a re-export with
no change in crane.yaml or secrets/ is byte-identical.

Also writes runtime/compose.env (CRANE_HTTP_PORT): the one value compose needs for
interpolation, read by the launcher.
"""

from __future__ import annotations

import hashlib
import json
import os
import secrets as _secrets
import sys
from typing import Any, Dict, List, Optional
from urllib.parse import quote

from . import config as C

GATEWAY_ROUTE_ROOT = "http://gateway:8787/p/"
GATEWAY_SECRETS_DIR = "/secrets"
UPSTREAM = "http://crane:4001"
INBOUND_LISTEN = "0.0.0.0:4001"
KEY_PLACEHOLDER = "held-by-gateway"

DIR_MODE = 0o700
SECRET_MODE = 0o600


class ExportRefused(Exception):
    """validate() reported problems; nothing was written."""

    def __init__(self, problems: List[str]):
        super().__init__("configuration has problems")
        self.problems = problems


# ── files and secrets ─────────────────────────────────────────────────────────


def _ensure_dir(path: str) -> None:
    os.makedirs(path, mode=DIR_MODE, exist_ok=True)
    os.chmod(path, DIR_MODE)


def _write_atomic(path: str, data: bytes, mode: int) -> bool:
    """Write `data` to `path` with `mode`; skip the write if the content is unchanged.

    Returns True when the file was (re)written.
    """
    try:
        with open(path, "rb") as fh:
            if fh.read() == data:
                os.chmod(path, mode)
                return False
    except FileNotFoundError:
        pass
    tmp = f"{path}.tmp.{os.getpid()}"
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(fd, "wb") as fh:
            fh.write(data)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return True


def _write_in_place(path: str, data: bytes, mode: int) -> bool:
    """Rewrite `path` keeping its inode (skip if unchanged).

    For gateway.json: compose bind-mounts that single file, and a bind mount keeps
    pointing at the old inode after a rename, so an atomic replace would never reach
    the running gateway. A reader that catches the file half-written sees invalid
    JSON and refuses (503) until the write completes; it never sees a looser config.
    """
    try:
        with open(path, "rb") as fh:
            if fh.read() == data:
                os.chmod(path, mode)
                return False
    except FileNotFoundError:
        pass
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    with os.fdopen(fd, "wb") as fh:
        fh.write(data)
    os.chmod(path, mode)
    return True


def new_secret() -> str:
    """32 random bytes, url-safe base64 without padding."""
    return _secrets.token_urlsafe(32)


def ensure_secret(workdir: str, name: str) -> str:
    """Return the content of secrets/<name>, creating it (mode 0600) if missing."""
    sdir = os.path.join(workdir, "secrets")
    _ensure_dir(sdir)
    path = os.path.join(sdir, name)
    try:
        fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, SECRET_MODE)
    except FileExistsError:
        return read_secret(path)
    with os.fdopen(fd, "w", encoding="utf-8") as fh:
        fh.write(new_secret() + "\n")
    return read_secret(path)


def read_secret(path: str) -> str:
    with open(path, "r", encoding="utf-8") as fh:
        value = fh.read().strip()
    if not value:
        raise ExportRefused([f"{path} is empty; delete it to have a new one generated"])
    if any(c in value for c in "\r\n\x00"):
        raise ExportRefused([f"{path} must hold a single line"])
    return value


def sha256_hex(token: str) -> str:
    return hashlib.sha256(token.encode("utf-8")).hexdigest()


# ── builders (pure: cfg + secrets in, documents out) ──────────────────────────


def build_config_json(cfg: Dict[str, Any]) -> Dict[str, Any]:
    providers = []
    for p in cfg["providers"]:
        models = []
        for m in p["models"]:
            entry: Dict[str, Any] = {
                "id": m["id"],
                "input_per_mtok": C.to_decimal_string(m["input_per_mtok"]),
                "output_per_mtok": C.to_decimal_string(m["output_per_mtok"]),
                "currency": m["currency"],
                "vision": bool(m.get("vision") or False),
                "json_mode": bool(m.get("json_mode") or False),
            }
            if m.get("context") is not None:
                entry["context"] = m["context"]
            models.append(entry)
        entry_p = {
            "id": p["id"],
            "wire": p["wire"],
            "base_url": GATEWAY_ROUTE_ROOT + p["id"],
            "api_key": KEY_PLACEHOLDER,
            "models": models,
        }
        if p.get("max_tokens_param"):
            # some OpenAI-compatible providers reject `max_tokens` for newer models
            entry_p["max_tokens_param"] = p["max_tokens_param"]
        providers.append(entry_p)
    budget = cfg["budget"]
    return {
        "version": 1,
        "providers": providers,
        "roles": C.resolve_roles(cfg),
        "budget": {
            "mode": budget["mode"],
            "monthly_usd": C.to_decimal_string(budget["monthly_usd"]),
            "hourly_burn_usd": C.to_decimal_string(budget["hourly_burn_usd"]),
        },
        "identity": {
            "name": cfg["identity"]["name"],
            "concierge_name": cfg["identity"]["concierge_name"],
        },
    }


def _gateway_key_path(key_file: Optional[str]) -> Optional[str]:
    if not key_file:
        return None
    return GATEWAY_SECRETS_DIR + "/" + os.path.basename(key_file)


def build_gateway_json(cfg: Dict[str, Any], tokens: Dict[str, str],
                       internal_token: Optional[str] = None) -> Dict[str, Any]:
    """`tokens` maps principal -> token; only their sha256 reaches the file.

    `internal_token` is the token the application presents on the provider routes."""
    doc = {
        "internal_token_sha256": sha256_hex(internal_token) if internal_token else None,
        "inbound": {
            "listen": INBOUND_LISTEN,
            "upstream": UPSTREAM,
            "tokens": [{"principal": who, "sha256": sha256_hex(tok)}
                       for who, tok in sorted(tokens.items())],
        },
        "providers": {
            p["id"]: {"wire": p["wire"], "base_url": p["base_url"].rstrip("/"),
                      "key_file": _gateway_key_path(p.get("key_file"))}
            for p in cfg["providers"]
        },
        "extra_domains": sorted(set(cfg["egress"].get("extra_domains") or [])),
        "calls_per_day": cfg["egress"]["gateway_calls_per_day"],
    }
    if doc["internal_token_sha256"] is None:
        del doc["internal_token_sha256"]
    return doc


def _onoff(v: bool) -> str:
    return "true" if v else "false"


def build_crane_env(cfg: Dict[str, Any], s: Dict[str, str],
                    config_sha256: Optional[str] = None) -> Dict[str, str]:
    """`s` holds the secret values: operator, gateway_internal, pg_password, release_cookie,
    and when enabled engineer / bot_token. The operator and engineer tokens reach the
    environment only as sha256. Returns an insertion-ordered env mapping: fixed
    keys, enabled channels, autonomy preset, then autonomy.overrides last."""
    workhorse_provider = C.split_ref(cfg["roles"]["workhorse"])[0]
    budget = cfg["budget"]
    ch = cfg["channels"]
    env: Dict[str, str] = {
        "PORT": "4001",
        "DATABASE_URL": "postgres://crane:%s@postgres:5432/crane_events"
                        % quote(s["pg_password"], safe=""),
        "CRANE_CONFIG_JSON": "/config/runtime/config.json",
        "CRANE_ROUTING_MODE": "remote_only",
        "CRANE_ROUTING_REMOTE_PROFILE": workhorse_provider,
        "VENDOR_BUDGET_AUTOARM": "true",
        "VENDOR_BUDGET_AUTOARM_MAX_CALLS": str(budget["calls_per_2h"]),
        "VENDOR_BUDGET_AUTOARM_WINDOW_MINUTES": "120",
        "CRANE_COST_LEDGER_MODE": budget["mode"],
        "CRANE_OPERATOR_ALLOWED_TOKEN_SHA256": sha256_hex(s["operator"]),
        "CRANE_GATEWAY_TOKEN": s["gateway_internal"],
        "CRANE_TRUSTED_ORIGIN_CIDRS": "",
        "RELEASE_COOKIE": s["release_cookie"],
        "CRANE_CODEACT_ENABLED": _onoff(cfg["sandbox"]["code_act"]),
        "CRANE_CODEACT_ACTORS": "code-runner",
        "CRANE_SANDBOX_REQUIRE_FENCE": _onoff(cfg["sandbox"]["require_fence"]),
        "CRANE_MEMORY_LESSONS": "on" if cfg["memory"]["lessons"] else "off",
    }
    if config_sha256:
        # A change in config.json alone must still restart crane: compose recreates
        # a container when its environment changes, so the environment carries it.
        env["CRANE_CONFIG_SHA256"] = config_sha256
    if ch["engineer"]["enabled"]:
        env["CRANE_ENGINEER_ENABLED"] = "true"
        env["CRANE_ENGINEER_ALLOWED_TOKEN_SHA256"] = sha256_hex(s["engineer"])
    if ch["mcp"]["enabled"]:
        env["CRANE_MCP_ENABLED"] = "true"
        env["CRANE_MCP_ALLOWED_TOKENS"] = s["operator"]
    bot = ch["telegram"]
    if bot["enabled"]:
        env["TELEGRAM_BOT_TOKEN"] = s["bot_token"]
        ids = ",".join(str(x) for x in bot["operator_ids"])
        env["CRANE_TELEGRAM_OPERATOR_IDS"] = ids
        env["CRANE_TELEGRAM_ALLOWED_IDS"] = ids
    preset_and_overrides = C.autonomy_env(cfg)
    for k, v in preset_and_overrides.items():
        env.pop(k, None)
        env[k] = v
    return env


def render_env(env: Dict[str, str]) -> bytes:
    lines = ["# Generated by `crane export` from crane.yaml. Do not edit: edit crane.yaml.",
             "# Holds secrets (database password, release cookie, gateway token, bot token): "
             "keep it mode 0600."]
    for k, v in env.items():
        if any(c in v for c in "\r\n\x00"):
            raise ExportRefused([f"value for {k} spans several lines"])
        lines.append(f"{k}={v}")
    return ("\n".join(lines) + "\n").encode("utf-8")


def render_json(doc: Any) -> bytes:
    return (json.dumps(doc, indent=2, sort_keys=True, ensure_ascii=False) + "\n").encode("utf-8")


# ── entry point ───────────────────────────────────────────────────────────────


def export(cfg: Dict[str, Any], workdir: str) -> List[str]:
    """Validate `cfg`, create missing secrets, write the runtime files.

    Returns the paths written or confirmed unchanged (relative to workdir). Raises
    ExportRefused (nothing written) when validate() reports any problem.
    """
    problems = C.validate(cfg, check_files=True, base_dir=workdir)
    if problems:
        raise ExportRefused(problems)

    s: Dict[str, str] = {
        "operator": ensure_secret(workdir, "operator.token"),
        "gateway_internal": ensure_secret(workdir, "gateway_internal.token"),
        "pg_password": ensure_secret(workdir, "pg_password"),
        "release_cookie": ensure_secret(workdir, "release_cookie"),
    }
    tokens = {"operator": s["operator"]}
    if cfg["channels"]["engineer"]["enabled"]:
        s["engineer"] = ensure_secret(workdir, "engineer.token")
        tokens["engineer"] = s["engineer"]
    bot = cfg["channels"]["telegram"]
    if bot["enabled"]:
        s["bot_token"] = read_secret(os.path.join(workdir, bot["token_file"]))
    for p in cfg["providers"]:
        if p.get("key_file"):
            read_secret(os.path.join(workdir, p["key_file"]))  # refuse an empty key file

    rdir = os.path.join(workdir, "runtime")
    _ensure_dir(rdir)
    config_json = render_json(build_config_json(cfg))
    env = build_crane_env(cfg, s, hashlib.sha256(config_json).hexdigest())
    outputs = [
        # config.json carries no secret and is read by the crane container's own
        # (non-root) user, so it is world-readable; the other files are 0600.
        ("runtime/config.json", config_json, 0o644, _write_atomic),
        ("runtime/gateway.json", render_json(build_gateway_json(cfg, tokens, s["gateway_internal"])), SECRET_MODE,
         _write_in_place),
        ("runtime/crane.env", render_env(env), SECRET_MODE, _write_atomic),
        ("runtime/compose.env",
         render_env({"CRANE_HTTP_PORT": str(cfg["channels"]["http_port"])}), SECRET_MODE,
         _write_atomic),
    ]
    written = []
    for rel, data, mode, writer in outputs:
        writer(os.path.join(workdir, rel), data, mode)
        written.append(rel)
    return written


def main(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane export",
                                 description="Write runtime/ from crane.yaml (refuses if invalid).")
    ap.add_argument("--config", default="crane.yaml")
    ap.add_argument("--workdir", default=".")
    args = ap.parse_args(argv)
    try:
        cfg = C.load(os.path.join(args.workdir, args.config)
                     if not os.path.isabs(args.config) else args.config)
        written = export(cfg, args.workdir)
    except C.ConfigError as e:
        print(f"export: {e}", file=sys.stderr)
        return 1
    except ExportRefused as e:
        print("export refused: crane.yaml has problems:", file=sys.stderr)
        for p in e.problems:
            print(f"  - {p}", file=sys.stderr)
        return 1
    for rel in written:
        print(f"wrote {rel}")
    return 0
