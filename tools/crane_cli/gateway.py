# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""The gateway: crane's only door in and only route out.

Three listeners, all in one process (stdlib only):

  inbound  :4001  Published by compose on the host's 127.0.0.1 only. Every request needs
                  `Authorization: Bearer <token>` whose sha256 is listed in gateway.json;
                  it is then forwarded unchanged to crane plus `x-crane-principal`.
                  `GET /health` without a token answers only {"ok": true|false}.
  provider :8787  Internal network only (never published). `ANY /p/<id>/<rest>` goes to
                  the provider's base_url + /<rest> with the provider key injected; any
                  key-like header sent by crane is dropped. `GET /_gateway/stats` reports
                  the counters (readable without the internal token).
  connect  :8788  Internal network only. HTTP CONNECT tunnels, allowed only to hosts in
                  extra_domains (exact host, or ".suffix" for its subdomains) on port 443.

Provider routes and CONNECT need the internal token (`Authorization: Bearer` or
`x-api-key`) whose sha256 is `internal_token_sha256` in gateway.json: missing or wrong
is 401 (nothing forwarded, nothing counted); no hash configured is 503. The token is
never sent upstream.

Fail closed: when gateway.json is missing or invalid every request gets 503. The config
is re-read when its modification time (or size, or inode) changes. The daily cap counts
admitted provider calls and tunnels per UTC day, in memory: a gateway restart resets it.
The log has one line per request: method, route, status, milliseconds, bytes. No
headers, bodies, query strings or keys are ever logged.
"""

from __future__ import annotations

import datetime as _dt
import hashlib
import hmac
import http.client
import ipaddress
import json
import os
import re
import select
import socket
import ssl
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Dict, Iterable, List, Optional, Tuple
from urllib.parse import unquote, urlsplit

UPSTREAM_TIMEOUT = 600.0
HEALTH_TIMEOUT = 10.0
CONNECT_TIMEOUT = 30.0
CHUNK = 64 * 1024
DEFAULT_ANTHROPIC_VERSION = "2023-06-01"
PROVIDER_ID_RE = re.compile(r"^[a-z][a-z0-9_]{0,30}$")
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
WIRES = ("openai", "anthropic")
METHODS = ("GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS")

HOP_BY_HOP = frozenset({
    "connection", "keep-alive", "proxy-authenticate", "proxy-authorization", "te",
    "trailer", "trailers", "transfer-encoding", "upgrade", "proxy-connection",
})
# Never sent on to a provider: credentials of the inside, and identity/forwarding hints.
PROVIDER_DROP = frozenset({
    "authorization", "x-api-key", "api-key", "cookie", "host", "content-length",
    "x-crane-principal", "forwarded", "x-forwarded-for", "x-forwarded-host",
    "x-forwarded-proto", "x-real-ip",
})


# ── configuration ─────────────────────────────────────────────────────────────


class ConfigInvalid(Exception):
    pass


def parse_config(doc: Any) -> Dict[str, Any]:
    """Check the structure of gateway.json; return a normalized copy or raise ConfigInvalid."""
    if not isinstance(doc, dict):
        raise ConfigInvalid("top level must be an object")
    inbound = doc.get("inbound")
    if not isinstance(inbound, dict):
        raise ConfigInvalid("inbound missing")
    up = urlsplit(str(inbound.get("upstream", "")))
    if up.scheme != "http" or not up.hostname:
        raise ConfigInvalid("inbound.upstream must be http://host:port")
    tokens = inbound.get("tokens")
    if not isinstance(tokens, list):
        raise ConfigInvalid("inbound.tokens must be a list")
    tok_out = []
    for t in tokens:
        if (not isinstance(t, dict) or not isinstance(t.get("principal"), str)
                or not re.fullmatch(r"[a-z][a-z0-9_-]{0,31}", t["principal"])
                or not isinstance(t.get("sha256"), str) or not SHA256_RE.match(t["sha256"])):
            raise ConfigInvalid("inbound.tokens entries must be {principal, sha256}")
        tok_out.append((t["principal"], bytes.fromhex(t["sha256"])))
    providers = doc.get("providers")
    if not isinstance(providers, dict):
        raise ConfigInvalid("providers must be an object")
    prov_out = {}
    for pid, p in providers.items():
        if not PROVIDER_ID_RE.match(str(pid)) or not isinstance(p, dict):
            raise ConfigInvalid(f"provider {pid!r} malformed")
        if p.get("wire") not in WIRES:
            raise ConfigInvalid(f"provider {pid}: wire")
        u = urlsplit(str(p.get("base_url", "")))
        if u.scheme not in ("http", "https") or not u.hostname or u.username or u.password \
                or u.query or u.fragment:
            raise ConfigInvalid(f"provider {pid}: base_url")
        try:
            port = u.port
        except ValueError as e:
            raise ConfigInvalid(f"provider {pid}: base_url port") from e
        kf = p.get("key_file")
        if kf is not None and not isinstance(kf, str):
            raise ConfigInvalid(f"provider {pid}: key_file")
        prov_out[pid] = {
            "wire": p["wire"], "scheme": u.scheme, "host": u.hostname,
            "port": port or (443 if u.scheme == "https" else 80),
            "path": u.path.rstrip("/"), "key_file": kf,
        }
    domains = doc.get("extra_domains", [])
    if not isinstance(domains, list) or not all(isinstance(d, str) and d for d in domains):
        raise ConfigInvalid("extra_domains must be a list of host names")
    cap = doc.get("calls_per_day")
    if not isinstance(cap, int) or isinstance(cap, bool) or cap <= 0:
        raise ConfigInvalid("calls_per_day must be a positive integer")
    internal = doc.get("internal_token_sha256")
    internal_digest = (bytes.fromhex(internal)
                       if isinstance(internal, str) and SHA256_RE.match(internal) else None)
    return {
        "listen": str(inbound.get("listen", "0.0.0.0:4001")),
        "internal_token": internal_digest,
        "upstream": (up.hostname, up.port or 80),
        "tokens": tok_out,
        "providers": prov_out,
        "extra_domains": [d.lower().rstrip(".") for d in domains],
        "calls_per_day": cap,
    }


class ConfigStore:
    """Holds the parsed gateway.json; re-reads it when the file changes.

    get() returns None while the file is missing or invalid: callers must refuse.
    """

    def __init__(self, path: str):
        self.path = path
        self._lock = threading.Lock()
        self._sig: Optional[Tuple[int, int, int]] = None
        self._cfg: Optional[Dict[str, Any]] = None
        self.error: Optional[str] = "not loaded"

    def get(self) -> Optional[Dict[str, Any]]:
        try:
            st = os.stat(self.path)
            sig = (st.st_mtime_ns, st.st_size, st.st_ino)
        except OSError:
            with self._lock:
                self._sig, self._cfg, self.error = None, None, "gateway.json unreadable"
            return None
        with self._lock:
            if sig != self._sig:
                self._sig = sig
                try:
                    with open(self.path, "r", encoding="utf-8") as fh:
                        self._cfg = parse_config(json.load(fh))
                    self.error = None
                    log("config", "(re)loaded", 0, 0, 0)
                except (OSError, ValueError, ConfigInvalid) as e:
                    self._cfg = None
                    self.error = f"gateway.json invalid: {type(e).__name__}"
                    log("config", "invalid", 0, 0, 0)
            return self._cfg


# ── counters and the daily cap ────────────────────────────────────────────────


class Counters:
    def __init__(self) -> None:
        self._lock = threading.Lock()
        self.day = self._today()
        self.calls_today = 0
        self.refused_today = 0
        self.per: Dict[str, Dict[str, int]] = {}
        self.started = time.time()

    @staticmethod
    def _today() -> str:
        return _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%d")

    def _roll(self) -> None:
        today = self._today()
        if today != self.day:
            self.day, self.calls_today, self.refused_today = today, 0, 0

    def admit(self, key: str, cap: int) -> bool:
        """Count one call against the cap; False (and nothing counted) when it is reached."""
        with self._lock:
            self._roll()
            if self.calls_today >= cap:
                self.refused_today += 1
                return False
            self.calls_today += 1
            c = self.per.setdefault(key, {"calls": 0, "bytes_up": 0, "bytes_down": 0, "errors": 0})
            c["calls"] += 1
            return True

    def add(self, key: str, up: int = 0, down: int = 0, error: bool = False) -> None:
        with self._lock:
            c = self.per.setdefault(key, {"calls": 0, "bytes_up": 0, "bytes_down": 0, "errors": 0})
            c["bytes_up"] += up
            c["bytes_down"] += down
            c["errors"] += 1 if error else 0

    def snapshot(self, cap: Optional[int]) -> Dict[str, Any]:
        with self._lock:
            self._roll()
            return {
                "day_utc": self.day, "calls_today": self.calls_today,
                "refused_today": self.refused_today, "calls_per_day": cap,
                "per_route": json.loads(json.dumps(self.per)),
                "uptime_s": int(time.time() - self.started),
            }


# ── logging ───────────────────────────────────────────────────────────────────

_log_lock = threading.Lock()


def log(method: str, route: str, status: int, ms: int, nbytes: int) -> None:
    ts = _dt.datetime.now(_dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    with _log_lock:
        sys.stderr.write(f"{ts} {method} {route} {status} {ms}ms {nbytes}B\n")
        sys.stderr.flush()


# ── request target checks ─────────────────────────────────────────────────────


def safe_target(target: str) -> Optional[Tuple[str, str]]:
    """Return (path, query) for an origin-form target that cannot escape its route.

    Refuses: absolute-form (http://...), authority tricks (//host), CR/LF and other
    control characters, backslashes, and any dot segment or encoded slash, also after
    repeated percent-decoding.
    """
    if not target or not target.startswith("/") or target.startswith("//"):
        return None
    if any(ord(c) < 0x21 or ord(c) == 0x7F for c in target) or "\\" in target or "#" in target:
        return None
    path, _, query = target.partition("?")
    for seg in path.split("/"):
        cur = seg
        for _ in range(4):
            if cur in (".", "..") or "/" in cur or "\\" in cur or any(
                    ord(c) < 0x20 or ord(c) == 0x7F for c in cur):
                return None
            nxt = unquote(cur)
            if nxt == cur:
                break
            cur = nxt
        else:
            return None  # still changing after several decodes: refuse
    return path, query


def host_allowed(host: str, allow: Iterable[str]) -> bool:
    host = host.lower().rstrip(".")
    for entry in allow:
        if entry.startswith("."):
            if host.endswith(entry) and len(host) > len(entry):
                return True
        elif host == entry:
            return True
    return False


def internal_token_check(headers: Any, cfg: Dict[str, Any]) -> Optional[Tuple[int, Dict[str, str]]]:
    """Guard for provider routes and CONNECT: None when the caller may pass, else (status, body).

    No configured hash: 503 (closed, never "allow all"). Otherwise the request must
    carry the internal token as `Authorization: Bearer <t>` or `x-api-key: <t>`.
    """
    expected = cfg.get("internal_token")
    if expected is None:
        return 503, {"error": "gateway has no internal token configured"}
    presented: List[str] = []
    for v in headers.get_all("Authorization") or []:
        scheme, _, tok = v.strip().partition(" ")
        if scheme.lower() == "bearer" and tok.strip():
            presented.append(tok.strip())
    presented.extend(v.strip() for v in headers.get_all("x-api-key") or [] if v.strip())
    ok = False
    for tok in presented:  # compare all: no early exit
        if hmac.compare_digest(hashlib.sha256(tok.encode("utf-8")).digest(), expected):
            ok = True
    if ok:
        return None
    return 401, {"error": "internal token missing or wrong"}


# ── shared handler machinery ──────────────────────────────────────────────────


class _Base(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "crane-gateway"
    sys_version = ""
    gw: "Gateway"  # set on the subclass by Gateway

    def log_message(self, fmt: str, *args: Any) -> None:  # silence http.server's own log
        pass

    def log_request(self, code: Any = "-", size: Any = "-") -> None:
        pass

    headers_out = False
    route = "-"

    def send_json(self, status: int, doc: Any, extra: Optional[Dict[str, str]] = None) -> int:
        if self.headers_out:
            return 0
        self.headers_out = True
        body = (json.dumps(doc) + "\n").encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        for k, v in (extra or {}).items():
            self.send_header(k, v)
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)
        self.close_connection = True
        return len(body)

    def request_body_iter(self) -> Tuple[Optional[str], Optional[Iterable[bytes]], Optional[str]]:
        """Return (framing, iterator, error). framing: "length:<n>", "chunked" or None."""
        te = self.headers.get_all("Transfer-Encoding") or []
        cl = self.headers.get_all("Content-Length") or []
        if te and cl:
            return None, None, "both Transfer-Encoding and Content-Length"
        if te:
            if [v.strip().lower() for v in ",".join(te).split(",")] != ["chunked"]:
                return None, None, "unsupported Transfer-Encoding"
            return "chunked", self._read_chunked(), None
        if cl:
            if len(set(v.strip() for v in cl)) != 1 or not cl[0].strip().isdigit():
                return None, None, "bad Content-Length"
            n = int(cl[0].strip())
            return f"length:{n}", self._read_length(n), None
        return None, iter(()), None

    def _read_length(self, n: int) -> Iterable[bytes]:
        left = n
        while left > 0:
            data = self.rfile.read(min(CHUNK, left))
            if not data:
                raise ConnectionError("client closed during body")
            left -= len(data)
            yield data

    def _read_chunked(self) -> Iterable[bytes]:
        while True:
            line = self.rfile.readline(1024)
            if not line.endswith(b"\n"):
                raise ConnectionError("bad chunk header")
            size_txt = line.split(b";", 1)[0].strip()
            try:
                size = int(size_txt, 16)
            except ValueError as e:
                raise ConnectionError("bad chunk size") from e
            if size == 0:
                while True:  # trailers, discarded
                    t = self.rfile.readline(8192)
                    if t in (b"\r\n", b"\n", b""):
                        return
            left = size
            while left > 0:
                data = self.rfile.read(min(CHUNK, left))
                if not data:
                    raise ConnectionError("client closed during chunk")
                left -= len(data)
                yield data
            self.rfile.readline(4)  # CRLF after the chunk

    def forward(self, conn: http.client.HTTPConnection, path: str,
                headers: List[Tuple[str, str]], route_key: Optional[str]) -> Tuple[int, int, int]:
        """Send this request (body streamed) on `conn`, stream the response back.

        Returns (status, bytes_up, bytes_down).
        """
        framing, body, err = self.request_body_iter()
        if err:
            return 400, 0, self.send_json(400, {"error": err})
        conn.putrequest(self.command, path, skip_host=True, skip_accept_encoding=True)
        for k, v in headers:
            conn.putheader(k, v)
        if framing == "chunked":
            conn.putheader("Transfer-Encoding", "chunked")
        elif framing and framing.startswith("length:"):
            conn.putheader("Content-Length", framing.split(":", 1)[1])
        conn.endheaders()
        up = 0
        for data in body or ():
            up += len(data)
            if framing == "chunked":
                conn.send(b"%x\r\n" % len(data) + data + b"\r\n")
            else:
                conn.send(data)
        if framing == "chunked":
            conn.send(b"0\r\n\r\n")
        resp = conn.getresponse()
        status = resp.status
        self.headers_out = True
        self.send_response_only(status, resp.reason)
        self.send_header("Date", self.date_time_string())
        connection_listed = {t.strip().lower() for v in resp.headers.get_all("Connection") or []
                             for t in v.split(",")}
        length = resp.getheader("Content-Length")
        no_body = self.command == "HEAD" or status in (204, 304) or 100 <= status < 200
        for k, v in resp.getheaders():
            lk = k.lower()
            if lk in HOP_BY_HOP or lk in connection_listed or lk == "content-length":
                continue
            self.send_header(k, v)
        chunked_out = False
        if length is not None and length.strip().isdigit():
            self.send_header("Content-Length", length.strip())
        elif not no_body:
            self.send_header("Transfer-Encoding", "chunked")
            chunked_out = True
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True
        down = 0
        if not no_body:
            while True:
                data = resp.read1(CHUNK) if hasattr(resp, "read1") else resp.read(CHUNK)
                if not data:
                    break
                down += len(data)
                if chunked_out:
                    self.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
                else:
                    self.wfile.write(data)
                self.wfile.flush()
            if chunked_out:
                self.wfile.write(b"0\r\n\r\n")
        resp.close()
        return status, up, down

    @staticmethod
    def _connection_tokens(headers: Any) -> set:
        return {t.strip().lower() for v in headers.get_all("Connection") or []
                for t in v.split(",") if t.strip()}


# ── inbound door ──────────────────────────────────────────────────────────────


class InboundHandler(_Base):
    def _handle(self) -> None:
        t0 = time.monotonic()
        status, nbytes = 500, 0
        try:
            self.route, status, nbytes = self._dispatch()
        except (ConnectionError, socket.timeout, OSError, http.client.HTTPException):
            status = 502
            self.close_connection = True
            try:
                nbytes = self.send_json(502, {"error": "upstream unavailable"})
            except OSError:
                pass
        finally:
            log(self.command, self.route, status, int((time.monotonic() - t0) * 1000), nbytes)

    def _dispatch(self) -> Tuple[str, int, int]:
        cfg = self.gw.config.get()
        if cfg is None:
            return "-", 503, self.send_json(503, {"error": "gateway configuration unavailable"})
        t = safe_target(self.path)
        if t is None:
            return "(refused)", 400, self.send_json(400, {"error": "request target refused"})
        path, _query = t
        self.route = path
        principal = self._principal(cfg)
        if principal is None:
            if self.command in ("GET", "HEAD") and path == "/health":
                return "/health", 200, self._public_health(cfg)
            return path, 401, self.send_json(
                401, {"error": "unauthorized"}, {"WWW-Authenticate": 'Bearer realm="crane"'})
        conn_tokens = self._connection_tokens(self.headers)
        headers = []
        for k, v in self.headers.items():
            lk = k.lower()
            if lk in HOP_BY_HOP or lk in conn_tokens or lk in ("host", "content-length",
                                                               "x-crane-principal"):
                continue
            headers.append((k, v))
        host, port = cfg["upstream"]
        headers.append(("Host", f"{host}:{port}"))
        headers.append(("x-crane-principal", principal))
        conn = http.client.HTTPConnection(host, port, timeout=UPSTREAM_TIMEOUT)
        try:
            status, _up, down = self.forward(conn, self.path, headers, None)
        finally:
            conn.close()
        return path, status, down

    def _principal(self, cfg: Dict[str, Any]) -> Optional[str]:
        values = self.headers.get_all("Authorization") or []
        if len(values) != 1:
            return None
        scheme, _, token = values[0].strip().partition(" ")
        token = token.strip()
        if scheme.lower() != "bearer" or not token:
            return None
        digest = hashlib.sha256(token.encode("utf-8")).digest()
        found = None
        for principal, expected in cfg["tokens"]:  # compare against all: no early exit
            if hmac.compare_digest(digest, expected) and found is None:
                found = principal
        return found

    def _public_health(self, cfg: Dict[str, Any]) -> int:
        host, port = cfg["upstream"]
        ok = False
        conn = http.client.HTTPConnection(host, port, timeout=HEALTH_TIMEOUT)
        try:
            conn.request("GET", "/health", headers={"Host": f"{host}:{port}"})
            r = conn.getresponse()
            r.read(1024 * 1024)
            ok = r.status == 200
        except (OSError, http.client.HTTPException):
            ok = False
        finally:
            conn.close()
        return self.send_json(200 if ok else 503, {"ok": ok})


for _m in METHODS:
    setattr(InboundHandler, f"do_{_m}", InboundHandler._handle)


# ── provider routes ───────────────────────────────────────────────────────────


class ProviderHandler(_Base):
    def _handle(self) -> None:
        t0 = time.monotonic()
        status, nbytes = 500, 0
        try:
            self.route, status, nbytes = self._dispatch()
        except (ConnectionError, socket.timeout, OSError, http.client.HTTPException, ssl.SSLError):
            status = 502
            self.close_connection = True
            if self.route.startswith("/p/"):
                self.gw.counters.add(self.route.split("/")[2], error=True)
            try:
                nbytes = self.send_json(502, {"error": "provider unreachable"})
            except OSError:
                pass
        finally:
            log(self.command, self.route, status, int((time.monotonic() - t0) * 1000), nbytes)

    def _dispatch(self) -> Tuple[str, int, int]:
        cfg = self.gw.config.get()
        if self.command == "GET" and self.path == "/_gateway/stats":
            doc = self.gw.counters.snapshot(cfg["calls_per_day"] if cfg else None)
            doc["config_ok"] = cfg is not None
            doc["providers"] = sorted(cfg["providers"]) if cfg else []
            return "/_gateway/stats", (200 if cfg else 503), self.send_json(200 if cfg else 503, doc)
        if cfg is None:
            return "-", 503, self.send_json(503, {"error": "gateway configuration unavailable"})
        t = safe_target(self.path)
        if t is None:
            return "(refused)", 400, self.send_json(400, {"error": "request target refused"})
        denied = internal_token_check(self.headers, cfg)
        if denied:
            return "(unauthorized)", denied[0], self.send_json(denied[0], denied[1])
        path, query = t
        parts = path.split("/", 3)  # "", "p", id, rest
        if len(parts) < 3 or parts[1] != "p" or parts[2] not in cfg["providers"]:
            return "(no route)", 404, self.send_json(404, {"error": "no such provider route"})
        pid = parts[2]
        rest = parts[3] if len(parts) > 3 else ""
        route = self.route = f"/p/{pid}/{rest}"
        p = cfg["providers"][pid]
        key = None
        if p["key_file"]:
            try:
                with open(p["key_file"], "r", encoding="utf-8") as fh:
                    key = fh.read().strip()
            except OSError:
                key = None
            if not key or any(c in key for c in "\r\n"):
                return route, 503, self.send_json(503, {"error": f"key for provider {pid} unavailable"})
        if not self.gw.counters.admit(pid, cfg["calls_per_day"]):
            return route, 429, self.send_json(429, {
                "error": "gateway daily call cap reached",
                "calls_per_day": cfg["calls_per_day"],
                "resets": "00:00 UTC"})
        conn_tokens = self._connection_tokens(self.headers)
        headers: List[Tuple[str, str]] = []
        version = None
        for k, v in self.headers.items():
            lk = k.lower()
            if lk in HOP_BY_HOP or lk in conn_tokens or lk in PROVIDER_DROP:
                continue
            if lk == "anthropic-version":
                version = v
                continue
            headers.append((k, v))
        default_port = 443 if p["scheme"] == "https" else 80
        headers.append(("Host", p["host"] if p["port"] == default_port else f"{p['host']}:{p['port']}"))
        if p["wire"] == "anthropic":
            headers.append(("anthropic-version", version or DEFAULT_ANTHROPIC_VERSION))
            if key:
                headers.append(("x-api-key", key))
        elif key:
            headers.append(("Authorization", f"Bearer {key}"))
        upstream_path = p["path"] + "/" + rest + (("?" + query) if query else "")
        if p["scheme"] == "https":
            conn: http.client.HTTPConnection = http.client.HTTPSConnection(
                p["host"], p["port"], timeout=UPSTREAM_TIMEOUT, context=self.gw.tls)
        else:
            conn = http.client.HTTPConnection(p["host"], p["port"], timeout=UPSTREAM_TIMEOUT)
        try:
            status, up, down = self.forward(conn, upstream_path, headers, pid)
        finally:
            conn.close()
        self.gw.counters.add(pid, up=up, down=down, error=status >= 500)
        return route, status, down


for _m in METHODS:
    setattr(ProviderHandler, f"do_{_m}", ProviderHandler._handle)


# ── CONNECT proxy ─────────────────────────────────────────────────────────────


def _is_public(addr: str) -> bool:
    ip = ipaddress.ip_address(addr.split("%", 1)[0])
    return ip.is_global and not ip.is_multicast


class ConnectHandler(_Base):
    # Unbuffered reads: after the CONNECT header block, every byte the client sends
    # must reach the tunnel, so none may sit in a read buffer.
    rbufsize = 0

    def do_CONNECT(self) -> None:
        t0 = time.monotonic()
        route, status, nbytes = "CONNECT -", 500, 0
        try:
            route, status, nbytes = self._connect()
        finally:
            log("CONNECT", route, status, int((time.monotonic() - t0) * 1000), nbytes)

    def _refuse(self, route: str, status: int, msg: str) -> Tuple[str, int, int]:
        return route, status, self.send_json(status, {"error": msg})

    def _connect(self) -> Tuple[str, int, int]:
        cfg = self.gw.config.get()
        if cfg is None:
            return self._refuse("CONNECT -", 503, "gateway configuration unavailable")
        denied = internal_token_check(self.headers, cfg)
        if denied:
            return self._refuse("CONNECT (unauthorized)", denied[0], denied[1]["error"])
        target = self.path
        m = re.fullmatch(r"([A-Za-z0-9.-]{1,253}):(\d{1,5})", target or "")
        if not m:
            return self._refuse("CONNECT (malformed)", 400, "CONNECT target must be host:port")
        host, port = m.group(1).lower().rstrip("."), int(m.group(2))
        route = f"CONNECT {host}:{port}"
        if port not in self.gw.connect_ports or not host_allowed(host, cfg["extra_domains"]):
            return self._refuse(route, 403, "destination not in the egress allowlist")
        try:
            infos = socket.getaddrinfo(host, port, type=socket.SOCK_STREAM)
        except OSError:
            return self._refuse(route, 502, "cannot resolve destination")
        addrs = [i[4][0] for i in infos]
        if not self.gw.connect_allow_private and not all(_is_public(a) for a in addrs):
            return self._refuse(route, 403, "destination resolves to a non-public address")
        if not self.gw.counters.admit("connect", cfg["calls_per_day"]):
            return self._refuse(route, 429, "gateway daily call cap reached")
        upstream = None
        for addr in dict.fromkeys(addrs):  # each resolved address once, in resolver order
            try:
                upstream = socket.create_connection((addr, port), timeout=CONNECT_TIMEOUT)
                break
            except OSError:
                continue
        if upstream is None:
            self.gw.counters.add("connect", error=True)
            return self._refuse(route, 502, "cannot connect to destination")
        self.send_response_only(200, "Connection Established")
        self.end_headers()
        self.close_connection = True
        up, down = self._relay(upstream)
        self.gw.counters.add("connect", up=up, down=down)
        return route, 200, down

    def _relay(self, upstream: socket.socket) -> Tuple[int, int]:
        client = self.connection
        up = down = 0
        socks = [client, upstream]
        try:
            while True:
                r, _, x = select.select(socks, [], socks, UPSTREAM_TIMEOUT)
                if x or not r:
                    break
                for s in r:
                    data = s.recv(CHUNK)
                    if not data:
                        return up, down
                    if s is client:
                        upstream.sendall(data)
                        up += len(data)
                    else:
                        client.sendall(data)
                        down += len(data)
        except OSError:
            pass
        finally:
            upstream.close()
        return up, down

    def _not_allowed(self) -> None:
        self.send_json(405, {"error": "this port only accepts CONNECT"})
        log(self.command, "(not CONNECT)", 405, 0, 0)


for _m in METHODS:
    setattr(ConnectHandler, f"do_{_m}", ConnectHandler._not_allowed)


# ── the gateway object ────────────────────────────────────────────────────────


class _Server(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    request_queue_size = 64


def _split_listen(s: str) -> Tuple[str, int]:
    host, _, port = s.rpartition(":")
    return (host.strip("[]") or "0.0.0.0"), int(port)


class Gateway:
    """The three listeners sharing one ConfigStore and one set of Counters."""

    def __init__(self, config_path: str, inbound: Optional[Tuple[str, int]] = None,
                 provider: Tuple[str, int] = ("0.0.0.0", 8787),
                 connect: Tuple[str, int] = ("0.0.0.0", 8788),
                 tls: Optional[ssl.SSLContext] = None,
                 connect_ports: Iterable[int] = (443,),
                 connect_allow_private: bool = False):
        self.config = ConfigStore(config_path)
        self.counters = Counters()
        self.tls = tls or ssl.create_default_context()  # system CA store, hostname checked
        self.connect_ports = frozenset(connect_ports)
        self.connect_allow_private = connect_allow_private
        if inbound is None:
            cfg = self.config.get()
            inbound = _split_listen(cfg["listen"]) if cfg else ("0.0.0.0", 4001)
        self.servers: List[_Server] = []
        for addr, base in ((inbound, InboundHandler), (provider, ProviderHandler),
                           (connect, ConnectHandler)):
            handler = type(base.__name__, (base,), {"gw": self})
            self.servers.append(_Server(addr, handler))
        self._threads: List[threading.Thread] = []

    @property
    def ports(self) -> Tuple[int, int, int]:
        return tuple(s.server_address[1] for s in self.servers)  # type: ignore[return-value]

    def start(self) -> "Gateway":
        for s in self.servers:
            t = threading.Thread(target=s.serve_forever, kwargs={"poll_interval": 0.1}, daemon=True)
            t.start()
            self._threads.append(t)
        return self

    def stop(self) -> None:
        for s in self.servers:
            s.shutdown()
            s.server_close()


def main(argv: List[str]) -> int:
    import argparse

    ap = argparse.ArgumentParser(prog="crane gateway", description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--config", default="/config/gateway.json")
    ap.add_argument("--provider-listen", default="0.0.0.0:8787")
    ap.add_argument("--connect-listen", default="0.0.0.0:8788")
    args = ap.parse_args(argv)
    gw = Gateway(args.config, provider=_split_listen(args.provider_listen),
                 connect=_split_listen(args.connect_listen))
    inbound_port, provider_port, connect_port = gw.ports
    ok = gw.config.get() is not None
    sys.stderr.write(f"crane gateway: inbound :{inbound_port}, providers :{provider_port}, "
                     f"connect :{connect_port}; config {'ok' if ok else 'INVALID (refusing all)'}\n")
    gw.start()
    try:
        while True:
            time.sleep(3600)
    except KeyboardInterrupt:
        gw.stop()
    return 0
