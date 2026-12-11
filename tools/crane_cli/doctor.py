# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""`crane doctor`: one table of checks, each PASS / FAIL / WARN / SKIP with a fix hint.

Exit status is 1 when any check FAILs, else 0. Works with the stack down: it then
reports what it can (config, secrets, generated files, images) and SKIPs the rest.

The launcher gathers what cannot be seen from the tools container and passes it in:
  --stack up|down             whether the compose services are running
  --images NAME=yes|no,...    which images exist locally
  CRANE_DOCTOR_INSIDE         JSON printed by `doctor --inside` run in the gateway
                              container (provider probes and gateway counters)
  CRANE_DOCTOR_PERIMETER      JSON {"host:port": "open" | "blocked: <reason>"} from a
                              direct-connection probe run in the crane container

`doctor --inside` (in the gateway container) probes every provider through the
gateway's own provider route and prints that JSON. It sends the internal token read
from secrets/gateway_internal.token (under --workdir, or the file named by --token-file)
and also records what a request without it gets. It reads runtime/config.json on stdin
when given, to know a model id for the one-token fallback probe.
"""

from __future__ import annotations

import json
import os
import stat
import sys
from typing import Any, Callable, Dict, List, Optional, Tuple

from . import client as K
from . import config as C

PASS, FAIL, WARN, SKIP = "PASS", "FAIL", "WARN", "SKIP"
PERIMETER_PUBLIC = ("1.1.1.1:443", "example.com:443")
PERIMETER_CONTROL = "gateway:8787"

INTERNAL_TOKEN_FILE = os.path.join("secrets", "gateway_internal.token")
GATEWAY_SECRETS_DIR = "/secrets"   # where the compose `gateway` service mounts secrets/
NO_TOKEN_FIX = "run ./crane export (or ./crane up)"

Check = Tuple[str, str, str, str]  # name, result, reason, fix


def read_internal_token(path: str) -> Optional[str]:
    try:
        with open(path, "r", encoding="utf-8") as fh:
            value = fh.read().strip()
    except OSError:
        return None
    return value or None


def inside_token(token_file: Optional[str], workdir: str,
                 mounted: str = GATEWAY_SECRETS_DIR) -> Optional[str]:
    """The internal token as the --inside probe finds it. In the gateway container secrets/ is
    mounted at /secrets, not under the working directory; in a checkout it is under secrets/.
    An explicit --token-file is the only place looked at when one is given."""
    if token_file:
        return read_internal_token(token_file)
    for path in (os.path.join(mounted, os.path.basename(INTERNAL_TOKEN_FILE)),
                 os.path.join(workdir, INTERNAL_TOKEN_FILE)):
        token = read_internal_token(path)
        if token:
            return token
    return None


# ── offline checks ────────────────────────────────────────────────────────────


def check_config(workdir: str) -> Tuple[List[Check], Optional[Dict[str, Any]]]:
    path = os.path.join(workdir, "crane.yaml")
    try:
        cfg = C.load(path)
    except C.ConfigError as e:
        return [("config", FAIL, str(e), "run ./crane setup, or fix crane.yaml")], None
    problems = C.validate(cfg, check_files=True, base_dir=workdir)
    if problems:
        more = f" (+{len(problems) - 1} more)" if len(problems) > 1 else ""
        return [("config", FAIL, problems[0] + more, "run ./crane validate for the full list")], cfg
    return [("config", PASS, "crane.yaml is valid", "")], cfg


def _mode(path: str) -> Optional[int]:
    try:
        return stat.S_IMODE(os.stat(path).st_mode)
    except OSError:
        return None


def check_secrets(workdir: str, cfg: Optional[Dict[str, Any]]) -> List[Check]:
    sdir = os.path.join(workdir, "secrets")
    dmode = _mode(sdir)
    if dmode is None:
        return [("secrets", FAIL, "secrets/ does not exist", "run ./crane setup (or ./crane export)")]
    needed = ["operator.token", "pg_password", "release_cookie"]
    if cfg:
        try:
            if cfg["channels"]["engineer"]["enabled"]:
                needed.append("engineer.token")
            for p in cfg.get("providers") or []:
                if isinstance(p, dict) and isinstance(p.get("key_file"), str):
                    needed.append(os.path.basename(p["key_file"]))
            bot = cfg["channels"]["telegram"]
            if bot.get("enabled") and isinstance(bot.get("token_file"), str):
                needed.append(os.path.basename(bot["token_file"]))
        except (KeyError, TypeError):
            pass
    missing, loose = [], []
    for name in needed:
        m = _mode(os.path.join(sdir, name))
        if m is None:
            missing.append(name)
        elif m & 0o077:
            loose.append(f"{name} ({m:o})")
    if missing:
        return [("secrets", FAIL, "missing: " + ", ".join(missing),
                 "run ./crane export to create generated ones; write key files with ./crane provider")]
    if dmode & 0o077 or loose:
        what = ([f"secrets/ is {dmode:o}"] if dmode & 0o077 else []) + loose
        return [("secrets", WARN, "readable by others: " + ", ".join(what),
                 "chmod 700 secrets && chmod 600 secrets/*")]
    return [("secrets", PASS, f"{len(needed)} present, modes 0600 in a 0700 directory", "")]


def check_runtime(workdir: str) -> List[Check]:
    names = ("config.json", "gateway.json", "crane.env")
    paths = [os.path.join(workdir, "runtime", n) for n in names]
    missing = [n for n, p in zip(names, paths) if not os.path.exists(p)]
    if missing:
        return [("runtime-files", WARN, "not generated yet: " + ", ".join(missing),
                 "./crane up (or ./crane export) generates them")]
    try:
        src = os.stat(os.path.join(workdir, "crane.yaml")).st_mtime
        oldest = min(os.stat(p).st_mtime for p in paths)
    except OSError:
        return [("runtime-files", SKIP, "cannot compare ages", "")]
    if src > oldest:
        return [("runtime-files", WARN, "crane.yaml is newer than runtime/",
                 "./crane up applies the change (export + restart)")]
    return [("runtime-files", PASS, "runtime/ is up to date with crane.yaml", "")]


def check_images(images: Optional[str]) -> List[Check]:
    if not images:
        return [("images", SKIP, "not reported by the launcher", "")]
    pairs = [p.split("=", 1) for p in images.split(",") if "=" in p]
    absent = [n for n, v in pairs if v != "yes"]
    if absent:
        return [("images", WARN, "not built yet: " + ", ".join(absent), "./crane build (or ./crane up)")]
    return [("images", PASS, "built: " + ", ".join(n for n, _ in pairs), "")]


def check_settings(cfg: Optional[Dict[str, Any]]) -> List[Check]:
    if not cfg:
        return []
    try:
        a = cfg["autonomy"]
        ov = a.get("overrides") or {}
        b = cfg["budget"]
        return [
            ("autonomy", PASS, f"preset {a['preset']}" + (f", {len(ov)} override(s)" if ov else ""),
             ""),
            ("budget", PASS, f"mode {b['mode']}, {b['monthly_usd']} USD/month, "
                             f"{b['calls_per_2h']} calls per 2 h", ""),
        ]
    except (KeyError, TypeError):
        return []


# ── live checks ───────────────────────────────────────────────────────────────

Http = Callable[..., Tuple[int, Any]]


def check_door(url: str, token: Optional[str], http: Http) -> Tuple[List[Check], Optional[Dict[str, Any]]]:
    out: List[Check] = []

    def get(path: str, tok: Optional[str], timeout: float) -> Tuple[Optional[int], Any]:
        try:
            return http("GET", url + path, tok, timeout=timeout)
        except K.ClientError:
            return None, None

    code, doc = get("/health", None, 10)
    if code is None:
        return [("gateway", FAIL, f"nothing answers at {url}",
                 "./crane up; ./crane logs gateway")], None
    if code in (200, 503) and isinstance(doc, dict) and set(doc) == {"ok"}:
        if doc["ok"] is True:
            out.append(("gateway", PASS, f"door answers at {url}; crane reports healthy", ""))
        else:
            out.append(("gateway", WARN, "door answers, crane is not healthy (yet)",
                        "wait for boot, then ./crane logs crane"))
    elif code == 503:
        out.append(("gateway", FAIL, "gateway refuses everything: its configuration is invalid",
                    "./crane export, then ./crane logs gateway"))
        return out, None
    elif code == 200 and isinstance(doc, dict):
        out.append(("gateway", FAIL, "/health without a token returned crane's full health "
                    "document: something other than the gateway answers on this port",
                    "only the gateway may be published; check compose.yaml and channels.http_port"))
        return out, None
    else:
        out.append(("gateway", FAIL, f"unexpected answer to /health without token: HTTP {code}",
                    "is another service using this port? check channels.http_port"))
        return out, None

    health = None
    if token is None:
        out.append(("door-token", SKIP, "no secrets/operator.token", "./crane export"))
    else:
        code, doc = get("/health", token, 15)
        if code == 200 and isinstance(doc, dict) and set(doc) != {"ok"}:
            out.append(("door-token", PASS, "/health with the operator token reaches crane", ""))
            health = doc
        elif code == 401:
            out.append(("door-token", FAIL, "the gateway refuses the operator token",
                        "./crane up (re-export after a token change)"))
        else:
            out.append(("door-token", FAIL, f"/health with token: HTTP {code}", "./crane logs crane"))

    refused = []
    for label, tok in (("no token", None), ("wrong token", "not-a-valid-token")):
        code, _ = get("/budget/cost", tok, 10)
        if code != 401:
            refused.append(f"{label} -> HTTP {code}")
    if refused:
        out.append(("door-refuses", FAIL, "the door let a request through: " + "; ".join(refused),
                    "the gateway is not enforcing tokens: check that compose publishes the gateway, "
                    "not crane"))
    else:
        out.append(("door-refuses", PASS, "requests without a valid token get 401", ""))
    return out, health


def check_providers(cfg: Optional[Dict[str, Any]], inside: Optional[Dict[str, Any]],
                    token_present: bool = True) -> List[Check]:
    if inside is None:
        return [("providers", SKIP, "no probe from inside the gateway", "run through ./crane doctor")]
    if not token_present:
        return [("providers", FAIL, "secrets/gateway_internal.token is missing: the provider "
                 "routes cannot be probed", NO_TOKEN_FIX)]
    if inside.get("token_found") is False:
        return [("providers", FAIL, "the probe inside the gateway could not read the internal token "
                 "(looked in /secrets and secrets/): the provider routes were not probed, and this "
                 "says nothing about the provider keys", "./crane export, then ./crane up")]
    results = inside.get("providers") or {}
    ids = [p["id"] for p in (cfg or {}).get("providers") or [] if isinstance(p, dict)] or sorted(results)
    out: List[Check] = []
    for pid in ids:
        r = results.get(pid)
        if not isinstance(r, dict):
            out.append((f"provider:{pid}", FAIL, "not probed (not in gateway.json?)", "./crane up"))
            continue
        status = r.get("status")
        if status == 200:
            out.append((f"provider:{pid}", PASS, f"{r.get('probe')} -> 200", ""))
        elif status in (401, 403):
            out.append((f"provider:{pid}", FAIL, f"{r.get('probe')} -> {status}: key refused",
                        f"check the key file of {pid} (./crane provider)"))
        elif status == 429:
            out.append((f"provider:{pid}", WARN, f"{r.get('probe')} -> 429 (rate limit or gateway cap)",
                        "see gateway-cap below"))
        else:
            out.append((f"provider:{pid}", FAIL, f"{r.get('probe')} -> {status or r.get('detail')}",
                        "check base_url; a server on the host must listen on 0.0.0.0, "
                        "reached as host.containers.internal"))
    return out


def check_gateway_token(inside: Optional[Dict[str, Any]]) -> List[Check]:
    """Positive control on the internal-token guard: a provider-route request without it must be 401."""
    code = (inside or {}).get("no_token_status")
    if inside is None or "no_token_status" not in inside or code is None:
        return [("gateway-token", SKIP, "no unauthenticated probe of a provider route",
                 "run through ./crane doctor")]
    if code == 401:
        return [("gateway-token", PASS, "a provider-route request without the internal token gets 401", "")]
    return [("gateway-token", FAIL, f"a provider-route request without the internal token got HTTP {code}",
             "the gateway is not enforcing its internal token; ./crane export, then ./crane up")]


def check_perimeter(probe: Optional[Dict[str, Any]]) -> List[Check]:
    if not probe:
        return [("perimeter", SKIP, "no probe from inside the crane container", "run through ./crane doctor")]
    opened = [t for t in PERIMETER_PUBLIC if str(probe.get(t, "")).startswith("open")]
    if opened:
        return [("perimeter", FAIL, "the application container can reach the internet directly ("
                 + ", ".join(opened) + ")",
                 "crane must be on the internal network only; check compose.yaml networks")]
    if not str(probe.get(PERIMETER_CONTROL, "")).startswith("open"):
        return [("perimeter", WARN, "inconclusive: the probe could not reach the gateway either",
                 "./crane logs gateway; rerun ./crane doctor")]
    if not all(t in probe for t in PERIMETER_PUBLIC):
        return [("perimeter", WARN, "probe incomplete", "rerun ./crane doctor")]
    return [("perimeter", PASS, "direct connections from crane to public hosts fail; gateway reachable", "")]


def check_store(health: Optional[Dict[str, Any]]) -> List[Check]:
    if health is None:
        return [("store", SKIP, "no health document", "")]
    # The node answers "ok" on /health with its database down: the one field that tells is the
    # event count it queries from the store, which is null when the query fails.
    log = health.get("event_log")
    if isinstance(log, dict) and "durable_count_24h" in log:
        count = log.get("durable_count_24h")
        buf = health.get("event_log_fallback")
        buf = buf if isinstance(buf, dict) else {}
        pending, dropped = buf.get("pending") or 0, buf.get("dropped") or 0
        if isinstance(count, bool) or not isinstance(count, int):
            return [("store", FAIL, "crane cannot query its event store (the database is unreachable "
                     "or refuses the credentials); events are being buffered, not stored",
                     "./crane logs postgres, then ./crane logs crane")]
        if dropped:
            return [("store", FAIL, f"{dropped} event(s) were dropped while the database was unreachable",
                     "./crane logs postgres")]
        if pending:
            return [("store", WARN, f"the database answers, but {pending} event(s) still wait in the "
                     "fallback buffer", "./crane logs crane; run doctor again in a minute")]
        return [("store", PASS, f"the event store answers ({count} events in the last 24 h, none waiting)", "")]
    for key in ("store", "postgres", "database", "event_store", "db"):
        if key in health:
            v = health[key]
            ok = v is True or (isinstance(v, dict) and (v.get("ok") is True or v.get("status") in ("ok", "up")))
            if ok:
                return [("store", PASS, f"health.{key} reports the database reachable", "")]
            return [("store", FAIL, f"health.{key}: {K._short(v, 120)}", "./crane logs postgres")]
    return [("store", SKIP, "crane's /health has no database field", "./crane logs postgres")]


def check_health_degraded(health: Optional[Dict[str, Any]]) -> List[Check]:
    if health is None:
        return []
    degraded = health.get("degraded")
    if isinstance(degraded, list) and degraded:
        return [("crane-health", WARN, "degraded: " + ", ".join(map(str, degraded[:5]))
                 + (" ..." if len(degraded) > 5 else ""), "./crane rescue check")]
    return [("crane-health", PASS, "no degraded reasons reported", "")]


def check_cap(inside: Optional[Dict[str, Any]]) -> List[Check]:
    stats = (inside or {}).get("stats")
    if not isinstance(stats, dict):
        return [("gateway-cap", SKIP, "no counters from the gateway", "")]
    used, cap = stats.get("calls_today"), stats.get("calls_per_day")
    if not stats.get("config_ok", True):
        return [("gateway-cap", FAIL, "gateway configuration invalid", "./crane export; ./crane logs gateway")]
    res = WARN if isinstance(used, int) and isinstance(cap, int) and used >= cap * 0.9 else PASS
    return [("gateway-cap", res, f"{used} of {cap} calls used today (UTC)",
             "raise egress.gateway_calls_per_day if this is expected" if res == WARN else "")]


# ── assembly ──────────────────────────────────────────────────────────────────


def _env_json(name: str) -> Optional[Dict[str, Any]]:
    raw = os.environ.get(name)
    if not raw:
        return None
    try:
        doc = json.loads(raw)
    except ValueError:
        return None
    return doc if isinstance(doc, dict) else None


def run(workdir: str = ".", stack: str = "unknown", images: Optional[str] = None,
        inside: Optional[Dict[str, Any]] = None, perimeter: Optional[Dict[str, Any]] = None,
        http: Http = K.http_json, url: Optional[str] = None) -> List[Check]:
    checks, cfg = check_config(workdir)
    checks += check_secrets(workdir, cfg)
    checks += check_runtime(workdir)
    checks += check_images(images)
    if stack == "down":
        checks.append(("stack", WARN, "the stack is not running; live checks skipped", "./crane up"))
    else:
        url = url or K.base_url(workdir)
        try:
            token: Optional[str] = K.read_token(workdir)
        except K.ClientError:
            token = None
        door, health = check_door(url, token, http)
        checks += door
        checks += check_health_degraded(health)
        have_token = read_internal_token(os.path.join(workdir, INTERNAL_TOKEN_FILE)) is not None
        checks += check_providers(cfg, inside, have_token)
        checks += check_gateway_token(inside)
        checks += check_perimeter(perimeter)
        checks += check_store(health)
        checks += check_cap(inside)
    checks += check_settings(cfg)
    return checks


def render(checks: List[Check]) -> str:
    w = max([len(c[0]) for c in checks] + [5])
    lines = [f"{'CHECK':<{w}}  RESULT  DETAIL"]
    for name, res, reason, fix in checks:
        lines.append(f"{name:<{w}}  {res:<6}  {reason}")
        if fix and res != PASS:
            lines.append(f"{'':<{w}}          fix: {fix}")
    fails = sum(1 for c in checks if c[1] == FAIL)
    warns = sum(1 for c in checks if c[1] == WARN)
    lines.append("")
    lines.append(f"{len(checks)} checks: {fails} FAIL, {warns} WARN")
    return "\n".join(lines)


# ── --inside: probes run in the gateway container ─────────────────────────────


def inside_probe(gateway_json: str, models: Dict[str, str], provider_port: int = 8787,
                 http: Http = K.http_json, token: Optional[str] = None) -> Dict[str, Any]:
    base = f"http://127.0.0.1:{provider_port}"
    out: Dict[str, Any] = {"providers": {}, "stats": None, "no_token_status": None,
                           "token_found": token is not None}
    try:
        with open(gateway_json, "r", encoding="utf-8") as fh:
            gw = json.load(fh)
        providers = gw.get("providers") or {}
    except (OSError, ValueError, AttributeError) as e:
        out["error"] = f"cannot read gateway.json: {type(e).__name__}"
        providers = {}
    for pid in sorted(providers):
        if out["no_token_status"] is None:
            try:
                out["no_token_status"] = http("GET", f"{base}/p/{pid}/models", None, timeout=30)[0]
            except K.ClientError:
                pass
        wire = (providers[pid] or {}).get("wire")
        res: Dict[str, Any] = {"probe": "GET /models"}
        try:
            code, _ = http("GET", f"{base}/p/{pid}/models", token, timeout=30)
            res["status"] = code
            if code != 200 and wire == "anthropic" and models.get(pid):
                res["probe"] = "POST /messages (1 token)"
                code, _ = http("POST", f"{base}/p/{pid}/messages", token, timeout=60, body={
                    "model": models[pid], "max_tokens": 1,
                    "messages": [{"role": "user", "content": "ping"}]})
                res["status"] = code
        except K.ClientError:
            res["status"], res["detail"] = None, "gateway provider route unreachable"
        out["providers"][pid] = res
    try:
        code, doc = http("GET", f"{base}/_gateway/stats", None, timeout=10)
        if isinstance(doc, dict):
            out["stats"] = doc
    except K.ClientError:
        pass
    return out


def _models_from_stdin() -> Dict[str, str]:
    if sys.stdin is None or sys.stdin.isatty():
        return {}
    try:
        doc = json.loads(sys.stdin.read() or "{}")
        return {p["id"]: p["models"][0]["id"] for p in doc.get("providers", [])
                if p.get("models")}
    except (ValueError, KeyError, TypeError, AttributeError, IndexError):
        return {}


def main(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane doctor", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--inside", action="store_true", help="probe providers from the gateway container")
    ap.add_argument("--config", default="/config/gateway.json", help="gateway.json (with --inside)")
    ap.add_argument("--token-file", default=None,
                    help="internal token file (with --inside; default: gateway_internal.token in "
                         "/secrets, where the gateway service mounts it, else in secrets/ under --workdir)")
    ap.add_argument("--stack", choices=("up", "down", "unknown"), default="unknown")
    ap.add_argument("--images", default=None)
    ap.add_argument("--workdir", default=".")
    a = ap.parse_args(argv)
    try:
        if a.inside:
            tok = inside_token(a.token_file, a.workdir)
            print(json.dumps(inside_probe(a.config, _models_from_stdin(), token=tok), sort_keys=True))
            return 0
        checks = run(a.workdir, a.stack, a.images, _env_json("CRANE_DOCTOR_INSIDE"),
                     _env_json("CRANE_DOCTOR_PERIMETER"))
    except Exception as e:  # doctor must never end in a traceback
        print(f"doctor: internal error: {type(e).__name__}: {e}", file=sys.stderr)
        return 2
    print(render(checks))
    return 1 if any(c[1] == FAIL for c in checks) else 0
