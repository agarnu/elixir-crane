# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Gateway tests against a local fake upstream. No network beyond 127.0.0.1."""

import hashlib
import http.client
import json
import os
import shutil
import socket
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from crane_cli import gateway as G

OPERATOR_TOKEN = "op-token-for-tests"
ENGINEER_TOKEN = "eng-token-for-tests"
PROVIDER_KEY = "provider-key-from-file"
INTERNAL_TOKEN = "internal-token-for-tests"


class FakeUpstream:
    """Records every request; answers according to `mode` (json, chunked, big)."""

    def __init__(self):
        self.requests = []
        self.mode = "json"
        outer = self

        class H(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *a):
                pass

            def _any(self):
                n = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(n) if n else b""
                if self.headers.get("Transfer-Encoding", "").lower() == "chunked":
                    body = self._read_chunked()
                outer.requests.append({"method": self.command, "path": self.path,
                                       "headers": dict((k.lower(), v) for k, v in self.headers.items()),
                                       "header_list": list(self.headers.items()),
                                       "body": body})
                if outer.mode == "chunked":
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.end_headers()
                    for part in (b"data: one\n\n", b"data: two\n\n"):
                        self.wfile.write(b"%x\r\n%s\r\n" % (len(part), part))
                    self.wfile.write(b"0\r\n\r\n")
                    return
                if self.path.startswith("/health"):
                    doc = {"status": "ok", "degraded": [], "secret_detail": "x"}
                    status = 200
                elif self.path.startswith("/teapot"):
                    doc, status = {"short": "and stout"}, 418
                else:
                    doc = {"echo_len": len(body), "path": self.path}
                    status = 200
                data = json.dumps(doc).encode()
                self.send_response(status)
                self.send_header("Content-Type", "application/x-test+json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def _read_chunked(self):
                out = b""
                while True:
                    size = int(self.rfile.readline().strip(), 16)
                    if size == 0:
                        self.rfile.readline()
                        return out
                    out += self.rfile.read(size)
                    self.rfile.readline()

            do_GET = do_POST = do_PUT = do_DELETE = do_HEAD = _any

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


LOG_LINES = []


def setUpModule():
    G.log = lambda *a: LOG_LINES.append(" ".join(str(x) for x in a))


def sha(t):
    return hashlib.sha256(t.encode()).hexdigest()


class GatewayTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        self.up = FakeUpstream()
        self.key_path = os.path.join(self.tmp, "local.key")
        with open(self.key_path, "w") as fh:
            fh.write(PROVIDER_KEY + "\n")
        self.cfg_path = os.path.join(self.tmp, "gateway.json")
        self.write_config()
        self.gw = G.Gateway(self.cfg_path, inbound=("127.0.0.1", 0), provider=("127.0.0.1", 0),
                            connect=("127.0.0.1", 0)).start()
        self.inbound, self.provider, self.connect = self.gw.ports

    def tearDown(self):
        self.gw.stop()
        self.up.close()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write_config(self, cap=5000, extra_domains=(), raw=None, internal=sha(INTERNAL_TOKEN)):
        doc = {
            "internal_token_sha256": internal,
            "inbound": {"listen": "127.0.0.1:0", "upstream": f"http://127.0.0.1:{self.up.port}",
                        "tokens": [{"principal": "engineer", "sha256": sha(ENGINEER_TOKEN)},
                                   {"principal": "operator", "sha256": sha(OPERATOR_TOKEN)}]},
            "providers": {
                "local": {"wire": "openai", "base_url": f"http://127.0.0.1:{self.up.port}/v1",
                          "key_file": self.key_path},
                "anth": {"wire": "anthropic", "base_url": f"http://127.0.0.1:{self.up.port}/v1",
                         "key_file": self.key_path},
                "keyless": {"wire": "openai", "base_url": f"http://127.0.0.1:{self.up.port}",
                            "key_file": None},
            },
            "extra_domains": list(extra_domains),
            "calls_per_day": cap,
        }
        if internal is None:
            del doc["internal_token_sha256"]
        data = raw if raw is not None else json.dumps(doc)
        with open(self.cfg_path, "w") as fh:
            fh.write(data)
        # make sure the store sees a new signature even within one mtime tick
        st = os.stat(self.cfg_path)
        os.utime(self.cfg_path, ns=(st.st_atime_ns, st.st_mtime_ns + 1_000_000_000))

    def req(self, port, method, path, headers=None, body=None, raw_request=None, internal=True):
        """`internal=True` presents the internal token on the provider and CONNECT listeners
        unless the caller supplies its own Authorization / x-api-key."""
        guarded = port in (self.provider, self.connect)
        if raw_request is not None:
            if internal and guarded and b"authorization:" not in raw_request.lower():
                line, rest = raw_request.split(b"\r\n", 1)
                raw_request = line + b"\r\nAuthorization: Bearer " + INTERNAL_TOKEN.encode() + b"\r\n" + rest
            s = socket.create_connection(("127.0.0.1", port), timeout=10)
            s.sendall(raw_request)
            data = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
            s.close()
            return int(data.split(b" ", 2)[1]), data
        headers = dict(headers or {})
        if internal and guarded and not {k.lower() for k in headers} & {"authorization", "x-api-key"}:
            headers["Authorization"] = f"Bearer {INTERNAL_TOKEN}"
        c = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
        c.request(method, path, body=body, headers=headers)
        r = c.getresponse()
        data = r.read()
        c.close()
        return r.status, r, data

    # ── inbound door ──

    def test_no_token_is_401_and_upstream_not_called(self):
        status, _, _ = self.req(self.inbound, "POST", "/tasks", body=b'{"goal":"x"}',
                                headers={"Content-Type": "application/json"})
        self.assertEqual(status, 401)
        self.assertEqual(self.up.requests, [])

    def test_wrong_token_is_401(self):
        status, _, _ = self.req(self.inbound, "GET", "/jobs", headers={"Authorization": "Bearer nope"})
        self.assertEqual(status, 401)
        status, _, _ = self.req(self.inbound, "GET", "/jobs", headers={"Authorization": "Basic " + OPERATOR_TOKEN})
        self.assertEqual(status, 401)
        self.assertEqual(self.up.requests, [])

    def test_valid_token_forwards_with_principal_replaced(self):
        status, r, data = self.req(self.inbound, "POST", "/tasks?x=1", body=b'{"goal":"hi"}', headers={
            "Authorization": f"Bearer {OPERATOR_TOKEN}", "x-crane-principal": "engineer",
            "X-Crane-Principal": "root", "Content-Type": "application/json"})
        self.assertEqual(status, 200)
        self.assertEqual(r.getheader("Content-Type"), "application/x-test+json")
        self.assertEqual(len(self.up.requests), 1)
        got = self.up.requests[0]
        principals = [v for k, v in got["header_list"] if k.lower() == "x-crane-principal"]
        self.assertEqual(principals, ["operator"])
        self.assertEqual(got["headers"]["authorization"], f"Bearer {OPERATOR_TOKEN}")
        self.assertEqual(got["path"], "/tasks?x=1")
        self.assertEqual(got["body"], b'{"goal":"hi"}')

    def test_engineer_token_maps_to_engineer(self):
        self.req(self.inbound, "GET", "/jobs", headers={"Authorization": f"Bearer {ENGINEER_TOKEN}"})
        self.assertEqual(self.up.requests[0]["headers"]["x-crane-principal"], "engineer")

    def test_public_health_reveals_only_ok(self):
        status, _, data = self.req(self.inbound, "GET", "/health")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data), {"ok": True})

    def test_status_code_passthrough(self):
        status, r, data = self.req(self.inbound, "GET", "/teapot",
                                   headers={"Authorization": f"Bearer {OPERATOR_TOKEN}"})
        self.assertEqual(status, 418)
        self.assertEqual(json.loads(data), {"short": "and stout"})

    def test_upstream_down_is_502(self):
        self.up.close()
        status, _, _ = self.req(self.inbound, "GET", "/jobs",
                                headers={"Authorization": f"Bearer {OPERATOR_TOKEN}"})
        self.assertEqual(status, 502)

    # ── provider routes ──

    def test_provider_key_injected_and_caller_credentials_dropped(self):
        status, _, _ = self.req(self.provider, "POST", "/p/local/chat/completions", body=b"{}", headers={
            "Authorization": f"Bearer {INTERNAL_TOKEN}", "x-api-key": "inside-key",
            "Content-Type": "application/json"})
        self.assertEqual(status, 200)
        got = self.up.requests[0]
        self.assertEqual(got["path"], "/v1/chat/completions")
        self.assertNotIn(INTERNAL_TOKEN, json.dumps(got["header_list"]))
        self.assertEqual(got["headers"]["authorization"], f"Bearer {PROVIDER_KEY}")
        self.assertNotIn("x-api-key", got["headers"])
        auths = [v for k, v in got["header_list"] if k.lower() == "authorization"]
        self.assertEqual(auths, [f"Bearer {PROVIDER_KEY}"])

    def test_anthropic_wire(self):
        self.req(self.provider, "POST", "/p/anth/messages", body=b"{}",
                 headers={"Authorization": f"Bearer {INTERNAL_TOKEN}", "x-api-key": "inside"})
        got = self.up.requests[0]["headers"]
        self.assertEqual(got["x-api-key"], PROVIDER_KEY)
        self.assertNotIn("authorization", got)
        self.assertEqual(got["anthropic-version"], "2023-06-01")
        self.up.requests.clear()
        self.req(self.provider, "POST", "/p/anth/messages", body=b"{}",
                 headers={"anthropic-version": "caller-chosen-version"})
        self.assertEqual(self.up.requests[0]["headers"]["anthropic-version"], "caller-chosen-version")

    def test_keyless_provider_sends_no_key(self):
        self.req(self.provider, "GET", "/p/keyless/v1/models", headers={"Authorization": f"Bearer {INTERNAL_TOKEN}"})
        got = self.up.requests[0]
        self.assertEqual(got["path"], "/v1/models")
        self.assertNotIn("authorization", got["headers"])

    # ── internal token guard ──

    def test_provider_route_without_token_is_401(self):
        status, _, data = self.req(self.provider, "POST", "/p/local/chat/completions", body=b"{}",
                                   internal=False)
        self.assertEqual(status, 401)
        self.assertIn("error", json.loads(data))
        self.assertEqual(self.up.requests, [])
        stats = json.loads(self.req(self.provider, "GET", "/_gateway/stats", internal=False)[2])
        self.assertEqual(stats["calls_today"], 0)

    def test_provider_route_with_wrong_token_is_401(self):
        for h in ({"Authorization": "Bearer wrong"}, {"x-api-key": "wrong"},
                  {"Authorization": f"Basic {INTERNAL_TOKEN}"},
                  {"Authorization": OPERATOR_TOKEN}):
            status, _, _ = self.req(self.provider, "GET", "/p/local/models", headers=h)
            self.assertEqual(status, 401, h)
        self.assertEqual(self.up.requests, [])

    def test_internal_token_in_authorization_gets_real_key_upstream(self):
        status, _, _ = self.req(self.provider, "POST", "/p/local/chat/completions", body=b"{}",
                                headers={"Authorization": f"Bearer {INTERNAL_TOKEN}"})
        self.assertEqual(status, 200)
        got = self.up.requests[0]
        self.assertEqual(got["headers"]["authorization"], f"Bearer {PROVIDER_KEY}")
        self.assertNotIn(INTERNAL_TOKEN, json.dumps(got["header_list"]))

    def test_internal_token_in_x_api_key_gets_real_key_upstream(self):
        for pid, header in (("local", "authorization"), ("anth", "x-api-key")):
            self.up.requests.clear()
            status, _, _ = self.req(self.provider, "POST", f"/p/{pid}/messages", body=b"{}",
                                    headers={"x-api-key": INTERNAL_TOKEN})
            self.assertEqual(status, 200, pid)
            got = self.up.requests[0]
            self.assertIn(PROVIDER_KEY, got["headers"][header])
            self.assertNotIn(INTERNAL_TOKEN, json.dumps(got["header_list"]))
            self.assertEqual(len([k for k, _ in got["header_list"] if k.lower() == header]), 1)

    def test_no_internal_token_configured_is_503_but_door_works(self):
        for internal in (None, "not-hex", "ab" * 31):
            self.write_config(internal=internal)
            for headers in ({}, {"Authorization": f"Bearer {INTERNAL_TOKEN}"}):
                status, _, data = self.req(self.provider, "GET", "/p/local/models", headers=headers,
                                           internal=False)
                self.assertEqual(status, 503, internal)
                self.assertIn("internal token", json.loads(data)["error"])
            raw = b"CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"
            self.assertEqual(self.req(self.connect, None, None, raw_request=raw)[0], 503)
            status, _, _ = self.req(self.inbound, "GET", "/jobs",
                                    headers={"Authorization": f"Bearer {OPERATOR_TOKEN}"})
            self.assertEqual(status, 200)
            self.assertEqual(self.req(self.provider, "GET", "/_gateway/stats")[0], 200)
        self.assertEqual([r for r in self.up.requests if r["path"].startswith("/v1")], [])

    def test_connect_without_or_with_wrong_token_is_401(self):
        self.write_config(extra_domains=[".example.org"])
        raw = b"CONNECT api.example.org:443 HTTP/1.1\r\nHost: x\r\n\r\n"
        self.assertEqual(self.req(self.connect, None, None, raw_request=raw, internal=False)[0], 401)
        raw = (b"CONNECT api.example.org:443 HTTP/1.1\r\nHost: x\r\n"
               b"Authorization: Bearer wrong\r\n\r\n")
        self.assertEqual(self.req(self.connect, None, None, raw_request=raw)[0], 401)
        self.assertEqual(json.loads(self.req(self.provider, "GET", "/_gateway/stats")[2])["calls_today"], 0)

    def test_stats_readable_without_token(self):
        status, _, data = self.req(self.provider, "GET", "/_gateway/stats", internal=False)
        self.assertEqual(status, 200)
        self.assertTrue(json.loads(data)["config_ok"])

    def test_reload_picks_up_changed_internal_hash(self):
        self.assertEqual(self.req(self.provider, "GET", "/p/local/models")[0], 200)
        self.write_config(internal=sha("rotated-token"))
        self.assertEqual(self.req(self.provider, "GET", "/p/local/models")[0], 401)
        status, _, _ = self.req(self.provider, "GET", "/p/local/models",
                                headers={"Authorization": "Bearer rotated-token"})
        self.assertEqual(status, 200)

    def test_path_escape_refused(self):
        attempts = ["/p/local/../../admin", "/p/local/%2e%2e/admin", "/p/local/%252e%252e/x",
                    "/p/local/a%2fb", "/p/local/..%5cx", "/p/../p/local/x", "/p/local/./x",
                    "/p/local/a\\b"]
        for path in attempts:
            raw = f"GET {path} HTTP/1.1\r\nHost: x\r\n\r\n".encode()
            status, _ = self.req(self.provider, None, None, raw_request=raw)
            self.assertIn(status, (400, 404), path)
        for raw in (b"GET http://evil.example/p/local/x HTTP/1.1\r\nHost: x\r\n\r\n",
                    b"GET //evil.example/x HTTP/1.1\r\nHost: x\r\n\r\n"):
            status, _ = self.req(self.provider, None, None, raw_request=raw)
            self.assertIn(status, (400, 404), raw)
        self.assertEqual(self.up.requests, [])

    def test_unknown_provider_404(self):
        status, _, _ = self.req(self.provider, "GET", "/p/nope/models")
        self.assertEqual(status, 404)
        status, _, _ = self.req(self.provider, "GET", "/v1/models")
        self.assertEqual(status, 404)
        self.assertEqual(self.up.requests, [])

    def test_daily_cap_returns_429(self):
        self.write_config(cap=3)
        for _ in range(3):
            status, _, _ = self.req(self.provider, "GET", "/p/local/models")
            self.assertEqual(status, 200)
        status, _, data = self.req(self.provider, "GET", "/p/local/models")
        self.assertEqual(status, 429)
        self.assertIn("cap", json.loads(data)["error"])
        self.assertEqual(len(self.up.requests), 3)
        status, _, data = self.req(self.provider, "GET", "/_gateway/stats")
        stats = json.loads(data)
        self.assertEqual(stats["calls_today"], 3)
        self.assertEqual(stats["per_route"]["local"]["calls"], 3)

    def test_chunked_response_streams_through(self):
        self.up.mode = "chunked"
        status, r, data = self.req(self.provider, "POST", "/p/local/chat/completions", body=b"{}")
        self.assertEqual(status, 200)
        self.assertEqual(r.getheader("Content-Type"), "text/event-stream")
        self.assertEqual(data, b"data: one\n\ndata: two\n\n")

    def test_large_and_chunked_request_bodies(self):
        big = os.urandom(3 * 1024 * 1024)
        status, _, data = self.req(self.provider, "POST", "/p/local/upload", body=big,
                                   headers={"Content-Type": "application/octet-stream"})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data)["echo_len"], len(big))
        self.assertEqual(self.up.requests[-1]["body"], big)
        c = http.client.HTTPConnection("127.0.0.1", self.provider, timeout=10)
        c.request("POST", "/p/local/upload", body=iter([b"abc", b"defg"]),
                  headers={"Transfer-Encoding": "chunked",
                           "Authorization": f"Bearer {INTERNAL_TOKEN}"}, encode_chunked=True)
        r = c.getresponse()
        self.assertEqual(json.loads(r.read())["echo_len"], 7)
        c.close()
        self.assertEqual(self.up.requests[-1]["body"], b"abcdefg")

    def test_smuggling_framing_refused(self):
        raw = (b"POST /p/local/x HTTP/1.1\r\nHost: x\r\nContent-Length: 3\r\n"
               b"Transfer-Encoding: chunked\r\n\r\n0\r\n\r\n")
        status, _ = self.req(self.provider, None, None, raw_request=raw)
        self.assertEqual(status, 400)
        self.assertEqual(self.up.requests, [])

    # ── CONNECT ──

    def test_connect_not_allowlisted_refused(self):
        raw = b"CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n"
        status, _ = self.req(self.connect, None, None, raw_request=raw)
        self.assertEqual(status, 403)
        self.write_config(extra_domains=[".example.org"])
        for target in (b"example.com:443", b"example.org:443", b"api.example.org:80",
                       b"127.0.0.1:443"):
            raw = b"CONNECT " + target + b" HTTP/1.1\r\nHost: x\r\n\r\n"
            status, _ = self.req(self.connect, None, None, raw_request=raw)
            self.assertEqual(status, 403, target)

    def test_connect_allowlisted_tunnel_works(self):
        # The test listener is plain HTTP on a high port, on loopback: relax both
        # limits for this one instance only.
        gw = G.Gateway(self.cfg_path, inbound=("127.0.0.1", 0), provider=("127.0.0.1", 0),
                       connect=("127.0.0.1", 0), connect_ports=(self.up.port,),
                       connect_allow_private=True).start()
        try:
            self.write_config(extra_domains=["localhost"])
            s = socket.create_connection(("127.0.0.1", gw.ports[2]), timeout=10)
            s.sendall(b"CONNECT localhost:%d HTTP/1.1\r\nHost: x\r\nx-api-key: %s\r\n\r\n"
                      % (self.up.port, INTERNAL_TOKEN.encode()))
            head = b""
            while b"\r\n\r\n" not in head:
                head += s.recv(1)
            self.assertIn(b" 200 ", head)
            s.sendall(b"GET /through HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n")
            data = b""
            while True:
                chunk = s.recv(65536)
                if not chunk:
                    break
                data += chunk
            s.close()
            self.assertIn(b'"/through"', data)
        finally:
            gw.stop()

    def test_connect_port_rejects_plain_requests(self):
        status, _, _ = self.req(self.connect, "GET", "/p/local/models")
        self.assertEqual(status, 405)

    # ── fail closed and reload ──

    def test_broken_config_is_503_not_passthrough(self):
        self.write_config(raw="{not json")
        for port, path, headers in ((self.inbound, "/jobs", {"Authorization": f"Bearer {OPERATOR_TOKEN}"}),
                                    (self.inbound, "/health", {}),
                                    (self.provider, "/p/local/models", {})):
            status, _, _ = self.req(port, "GET", path, headers=headers)
            self.assertEqual(status, 503, (port, path))
        raw = b"CONNECT example.com:443 HTTP/1.1\r\nHost: x\r\n\r\n"
        self.assertEqual(self.req(self.connect, None, None, raw_request=raw)[0], 503)
        self.assertEqual(self.up.requests, [])

    def test_structurally_invalid_config_is_503(self):
        self.write_config(raw=json.dumps({"inbound": {"upstream": "http://x:1", "tokens": "all"},
                                          "providers": {}, "calls_per_day": 5}))
        status, _, _ = self.req(self.inbound, "GET", "/jobs", headers={"Authorization": "Bearer anything"})
        self.assertEqual(status, 503)

    def test_missing_config_is_503_and_reload_recovers(self):
        os.unlink(self.cfg_path)
        status, _, _ = self.req(self.provider, "GET", "/p/local/models")
        self.assertEqual(status, 503)
        self.write_config()
        status, _, _ = self.req(self.provider, "GET", "/p/local/models")
        self.assertEqual(status, 200)

    def test_reload_on_change_revokes_token(self):
        h = {"Authorization": f"Bearer {OPERATOR_TOKEN}"}
        self.assertEqual(self.req(self.inbound, "GET", "/jobs", headers=h)[0], 200)
        with open(self.cfg_path) as fh:
            doc = json.load(fh)
        doc["inbound"]["tokens"] = [t for t in doc["inbound"]["tokens"] if t["principal"] != "operator"]
        self.write_config(raw=json.dumps(doc))
        self.assertEqual(self.req(self.inbound, "GET", "/jobs", headers=h)[0], 401)

    def test_log_carries_no_secrets(self):
        LOG_LINES.clear()
        self.req(self.inbound, "POST", "/tasks?token=querysecret", body=b'{"goal":"bodysecret"}',
                 headers={"Authorization": f"Bearer {OPERATOR_TOKEN}"})
        self.req(self.provider, "POST", "/p/local/chat?k=querysecret", body=b"bodysecret",
                 headers={"Authorization": f"Bearer {INTERNAL_TOKEN}"})
        for _ in range(50):  # the line is written just after the response is sent
            if any("/p/local/chat" in line for line in LOG_LINES):
                break
            time.sleep(0.05)
        text = "\n".join(LOG_LINES)
        self.assertIn("/p/local/chat", text)
        for secret in (OPERATOR_TOKEN, PROVIDER_KEY, INTERNAL_TOKEN, "querysecret", "bodysecret"):
            self.assertNotIn(secret, text)

    def test_missing_key_file_refuses_provider(self):
        os.unlink(self.key_path)
        status, _, _ = self.req(self.provider, "GET", "/p/local/models")
        self.assertEqual(status, 503)
        self.assertEqual(self.up.requests, [])


class TargetTest(unittest.TestCase):
    def test_safe_target(self):
        self.assertEqual(G.safe_target("/p/x/v1/models?a=1"), ("/p/x/v1/models", "a=1"))
        for bad in ("", "x", "//h/x", "http://h/x", "/a/../b", "/a/%2E%2E/b", "/a\r\nX: y",
                    "/a b", "/a%2Fb", "/a/%25252e%25252e/b"):
            self.assertIsNone(G.safe_target(bad), bad)

    def test_host_allowed(self):
        allow = ["api.example.com", ".example.org"]
        self.assertTrue(G.host_allowed("api.example.com", allow))
        self.assertTrue(G.host_allowed("a.b.example.org", allow))
        self.assertFalse(G.host_allowed("example.org", allow))
        self.assertFalse(G.host_allowed("evilexample.org", allow))
        self.assertFalse(G.host_allowed("x.api.example.com", allow))


if __name__ == "__main__":
    unittest.main()
