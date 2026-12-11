# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""doctor: offline mode, the door's positive control, perimeter, provider probes."""

import io
import json
import os
import shutil
import tempfile
import threading
import unittest
from contextlib import redirect_stderr, redirect_stdout
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

from crane_cli import config as C
from crane_cli import doctor as D
from crane_cli import export as E
from crane_cli import gateway as G

try:
    import yaml
    HAVE_YAML = True
except ImportError:  # pragma: no cover
    HAVE_YAML = False


def results(checks):
    return {name: res for name, res, _, _ in checks}


class OpenServer:
    """Answers 200 to everything: stands in for crane (behind the gateway) or for a
    misconfigured install where crane itself is published without the gateway."""

    def __init__(self):
        class H(BaseHTTPRequestHandler):
            def log_message(self, *a):
                pass

            def do_GET(self):
                doc = {"status": "ok", "degraded": [], "active_jobs": 0} if self.path == "/health" \
                    else {"object": "list", "data": []}
                data = json.dumps(doc).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()


@unittest.skipUnless(HAVE_YAML, "PyYAML not installed")
class DoctorTest(unittest.TestCase):
    def setUp(self):
        G.log = lambda *a: None
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def make_install(self, base_url="http://127.0.0.1:9/v1"):
        cfg = {"providers": [{"id": "local", "wire": "openai", "base_url": base_url, "key_file": None,
                              "models": [{"id": "m", "input_per_mtok": 0, "output_per_mtok": 0,
                                          "currency": "USD"}]}],
               "roles": {"workhorse": "local/m"}}
        with open(os.path.join(self.tmp, "crane.yaml"), "w") as fh:
            yaml.safe_dump(cfg, fh)
        E.export(C.load(os.path.join(self.tmp, "crane.yaml")), self.tmp)

    def test_stack_down_no_config_never_tracebacks(self):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            code = D.main(["--workdir", self.tmp, "--stack", "down"])
        self.assertEqual(code, 1)
        text = out.getvalue()
        self.assertIn("config", text)
        self.assertIn("FAIL", text)
        self.assertIn("stack is not running", text)
        self.assertNotIn("Traceback", err.getvalue())

    def test_stack_down_valid_install(self):
        self.make_install()
        checks = D.run(self.tmp, stack="down", images="crane-tools=yes,crane=no")
        r = results(checks)
        self.assertEqual(r["config"], "PASS")
        self.assertEqual(r["secrets"], "PASS")
        self.assertEqual(r["runtime-files"], "PASS")
        self.assertEqual(r["images"], "WARN")
        self.assertEqual(r["stack"], "WARN")
        self.assertEqual(r["autonomy"], "PASS")
        self.assertNotIn("FAIL", r.values())

    def test_loose_secret_modes_warn(self):
        self.make_install()
        os.chmod(os.path.join(self.tmp, "secrets", "operator.token"), 0o644)
        r = results(D.run(self.tmp, stack="down"))
        self.assertEqual(r["secrets"], "WARN")

    def test_full_chain_through_real_gateway(self):
        crane = OpenServer()
        provider = OpenServer()
        self.make_install(base_url=f"http://127.0.0.1:{provider.port}/v1")
        gw_path = os.path.join(self.tmp, "runtime", "gateway.json")
        with open(gw_path) as fh:
            doc = json.load(fh)
        doc["inbound"]["upstream"] = f"http://127.0.0.1:{crane.port}"
        with open(gw_path, "w") as fh:
            json.dump(doc, fh)
        gw = G.Gateway(gw_path, inbound=("127.0.0.1", 0), provider=("127.0.0.1", 0),
                       connect=("127.0.0.1", 0)).start()
        try:
            with open(os.path.join(self.tmp, "secrets", "gateway_internal.token")) as fh:
                tok = fh.read().strip()
            inside = D.inside_probe(gw_path, {}, provider_port=gw.ports[1], token=tok)
            self.assertEqual(inside["providers"]["local"]["status"], 200)
            perimeter = {"1.1.1.1:443": "blocked: timeout", "example.com:443": "blocked: gaierror",
                         "gateway:8787": "open"}
            checks = D.run(self.tmp, stack="up", inside=inside, perimeter=perimeter,
                           url=f"http://127.0.0.1:{gw.ports[0]}")
            r = results(checks)
            for name in ("gateway", "door-token", "door-refuses", "provider:local", "gateway-token", "perimeter",
                         "gateway-cap", "crane-health"):
                self.assertEqual(r[name], "PASS", (name, checks))
            self.assertEqual(r["store"], "SKIP")
        finally:
            gw.stop()
            crane.close()
            provider.close()

    def test_gateway_token_check(self):
        self.assertEqual(results(D.check_gateway_token({"no_token_status": 401}))["gateway-token"], "PASS")
        self.assertEqual(results(D.check_gateway_token({"no_token_status": 200}))["gateway-token"], "FAIL")
        self.assertEqual(results(D.check_gateway_token({"no_token_status": 503}))["gateway-token"], "FAIL")
        self.assertEqual(results(D.check_gateway_token(None))["gateway-token"], "SKIP")
        self.assertEqual(results(D.check_gateway_token({"no_token_status": None}))["gateway-token"], "SKIP")

    def test_inside_probe_finds_the_token_where_the_gateway_service_mounts_it(self):
        # In the gateway container the working directory has no secrets/: the directory is
        # mounted at /secrets. The probe must find the token there, or every provider reads
        # "key refused" on a healthy install.
        mounted = os.path.join(self.tmp, "mounted-secrets")
        workdir = os.path.join(self.tmp, "empty-workdir")
        os.makedirs(mounted)
        os.makedirs(workdir)
        self.assertIsNone(D.inside_token(None, workdir, mounted=mounted))
        with open(os.path.join(mounted, "gateway_internal.token"), "w") as fh:
            fh.write("tok-from-mount\n")
        self.assertEqual(D.inside_token(None, workdir, mounted=mounted), "tok-from-mount")
        # a checkout (secrets/ under the working directory) still works when nothing is mounted
        os.makedirs(os.path.join(workdir, "secrets"))
        with open(os.path.join(workdir, "secrets", "gateway_internal.token"), "w") as fh:
            fh.write("tok-from-checkout\n")
        self.assertEqual(D.inside_token(None, workdir, mounted=os.path.join(self.tmp, "absent")),
                         "tok-from-checkout")
        # an explicit file is the only place looked at
        self.assertIsNone(D.inside_token(os.path.join(self.tmp, "no-such-file"), workdir, mounted=mounted))

    def test_store_check_reads_the_event_count_the_node_queries(self):
        ok = {"event_log": {"durable_count_24h": 14},
              "event_log_fallback": {"pending": 0, "dropped": 0}}
        self.assertEqual(results(D.check_store(ok))["store"], "PASS")
        # the node keeps answering "ok" with its database down; the count turns null
        down = {"status": "ok", "event_log": {"durable_count_24h": None},
                "event_log_fallback": {"pending": 0, "dropped": 0}}
        check = D.check_store(down)[0]
        self.assertEqual(check[1], "FAIL")
        self.assertIn("cannot query its event store", check[2])
        waiting = {"event_log": {"durable_count_24h": 3}, "event_log_fallback": {"pending": 2, "dropped": 0}}
        self.assertEqual(results(D.check_store(waiting))["store"], "WARN")
        lost = {"event_log": {"durable_count_24h": 3}, "event_log_fallback": {"pending": 0, "dropped": 5}}
        self.assertEqual(results(D.check_store(lost))["store"], "FAIL")
        # a zero count from a store that answers is a pass: a new install has written little
        self.assertEqual(results(D.check_store({"event_log": {"durable_count_24h": 0}}))["store"], "PASS")
        # no such field (an older node): nothing can be said
        self.assertEqual(results(D.check_store({"status": "ok"}))["store"], "SKIP")
        self.assertEqual(results(D.check_store(None))["store"], "SKIP")

    def test_a_probe_that_had_no_token_does_not_blame_the_provider_key(self):
        cfg = {"providers": [{"id": "a"}]}
        inside = {"token_found": False, "no_token_status": 401,
                  "providers": {"a": {"status": 401, "probe": "GET /models"}}}
        checks = D.check_providers(cfg, inside)
        self.assertEqual([c[0] for c in checks], ["providers"])
        self.assertEqual(checks[0][1], "FAIL")
        self.assertIn("could not read the internal token", checks[0][2])
        self.assertNotIn("key refused", checks[0][2])
        # with the token found, a 401 from the provider is still a refused key
        inside["token_found"] = True
        self.assertIn("key refused", D.check_providers(cfg, inside)[0][2])

    def test_probe_without_token_is_refused_and_provider_check_needs_token_file(self):
        crane = OpenServer()
        provider = OpenServer()
        self.make_install(base_url=f"http://127.0.0.1:{provider.port}/v1")
        gw_path = os.path.join(self.tmp, "runtime", "gateway.json")
        gw = G.Gateway(gw_path, inbound=("127.0.0.1", 0), provider=("127.0.0.1", 0),
                       connect=("127.0.0.1", 0)).start()
        try:
            inside = D.inside_probe(gw_path, {}, provider_port=gw.ports[1], token=None)
            self.assertEqual(inside["providers"]["local"]["status"], 401)
            self.assertEqual(inside["no_token_status"], 401)
            os.unlink(os.path.join(self.tmp, "secrets", "gateway_internal.token"))
            checks = D.run(self.tmp, stack="up", inside=inside, url=f"http://127.0.0.1:{crane.port}")
            hint = [c for c in checks if c[0] == "providers"][0]
            self.assertEqual(hint[1], "FAIL")
            self.assertIn("run ./crane export (or ./crane up)", hint[3])
            self.assertEqual(results(checks)["gateway-token"], "PASS")
            # a gateway that lets a tokenless request through is a FAIL
            self.assertEqual(results(D.check_gateway_token({"no_token_status": 200}))["gateway-token"], "FAIL")
        finally:
            gw.stop()
            crane.close()
            provider.close()

    def test_door_positive_control_fails_when_door_open(self):
        # crane published directly, no gateway: the no-token request succeeds -> FAIL
        crane = OpenServer()
        self.make_install()
        try:
            checks = D.run(self.tmp, stack="up", url=f"http://127.0.0.1:{crane.port}")
            r = results(checks)
            self.assertEqual(r["gateway"], "FAIL")
        finally:
            crane.close()

    def test_door_refuses_check(self):
        def http(method, url, token=None, body=None, timeout=0):
            if url.endswith("/health"):
                return (200, {"ok": True}) if token is None else (200, {"status": "ok"})
            return 200, {"spent": 0}  # the door let it through
        checks, _ = D.check_door("http://x", "tok", http)
        self.assertEqual(results(checks)["door-refuses"], "FAIL")

    def test_perimeter(self):
        self.assertEqual(results(D.check_perimeter({"1.1.1.1:443": "open", "example.com:443": "blocked",
                                                    "gateway:8787": "open"}))["perimeter"], "FAIL")
        self.assertEqual(results(D.check_perimeter({"1.1.1.1:443": "blocked", "example.com:443": "blocked",
                                                    "gateway:8787": "blocked"}))["perimeter"], "WARN")
        self.assertEqual(results(D.check_perimeter(None))["perimeter"], "SKIP")

    def test_provider_results(self):
        cfg = {"providers": [{"id": "a"}, {"id": "b"}, {"id": "c"}]}
        inside = {"providers": {"a": {"status": 200, "probe": "GET /models"},
                                "b": {"status": 401, "probe": "GET /models"}}}
        r = results(D.check_providers(cfg, inside))
        self.assertEqual((r["provider:a"], r["provider:b"], r["provider:c"]), ("PASS", "FAIL", "FAIL"))

    def test_garbage_env_does_not_crash(self):
        out = io.StringIO()
        with mock.patch.dict(os.environ, {"CRANE_DOCTOR_INSIDE": "{not json", "CRANE_DOCTOR_PERIMETER": "[]",
                                          "CRANE_URL": "http://127.0.0.1:9"}), \
                redirect_stdout(out), redirect_stderr(io.StringIO()):
            code = D.main(["--workdir", self.tmp, "--stack", "up"])
        self.assertEqual(code, 1)
        self.assertIn("nothing answers", out.getvalue())


if __name__ == "__main__":
    unittest.main()
