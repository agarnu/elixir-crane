# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Exporter: the three runtime files, secrets, modes, determinism, refusal."""

import hashlib
import io
import json
import os
import shutil
import stat
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout

from crane_cli import config as C
from crane_cli import export as E

try:
    import yaml
    HAVE_YAML = True
except ImportError:  # pragma: no cover
    HAVE_YAML = False


def cfg_fixture():
    return C.with_defaults({
        "providers": [
            {"id": "local", "wire": "openai", "base_url": "http://host.containers.internal:11434/v1/",
             "key_file": None,
             "models": [{"id": "small-model:9b", "input_per_mtok": 0, "output_per_mtok": 0,
                         "currency": "USD", "context": 32768}]},
            {"id": "remote", "wire": "anthropic", "base_url": "https://api.example.com/v1",
             "key_file": "secrets/remote.key",
             "models": [{"id": "big-model", "input_per_mtok": 3, "output_per_mtok": 15.5,
                         "currency": "USD", "vision": True}]},
        ],
        "roles": {"workhorse": "local/small-model:9b", "stronger": "remote/big-model",
                  "vision": "remote/big-model"},
        "egress": {"extra_domains": [".example.org", "api.example.net"], "gateway_calls_per_day": 777},
    })


def mode(path):
    return stat.S_IMODE(os.stat(path).st_mode)


def read_env(path):
    env = {}
    with open(path) as fh:
        for line in fh:
            line = line.rstrip("\n")
            if line and not line.startswith("#"):
                k, v = line.split("=", 1)
                env[k] = v
    return env


class ExportTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        os.makedirs(os.path.join(self.tmp, "secrets"))
        with open(os.path.join(self.tmp, "secrets", "remote.key"), "w") as fh:
            fh.write("remote-provider-key\n")

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def p(self, *parts):
        return os.path.join(self.tmp, *parts)

    @staticmethod
    def text(path):
        with open(path) as fh:
            return fh.read()

    @staticmethod
    def raw(path):
        with open(path, "rb") as fh:
            return fh.read()

    def test_writes_files_with_modes(self):
        written = E.export(cfg_fixture(), self.tmp)
        self.assertEqual(written, ["runtime/config.json", "runtime/gateway.json",
                                   "runtime/crane.env", "runtime/compose.env"])
        self.assertEqual(mode(self.p("runtime")), 0o700)
        self.assertEqual(mode(self.p("secrets")), 0o700)
        for name in ("gateway.json", "crane.env", "compose.env"):
            self.assertEqual(mode(self.p("runtime", name)), 0o600, name)
        self.assertEqual(mode(self.p("runtime", "config.json")), 0o644)
        for name in ("operator.token", "pg_password", "release_cookie"):
            self.assertEqual(mode(self.p("secrets", name)), 0o600, name)
            with open(self.p("secrets", name)) as fh:
                self.assertGreaterEqual(len(fh.read().strip()), 43)
        self.assertFalse(os.path.exists(self.p("secrets", "engineer.token")))

    def test_config_json_shape(self):
        E.export(cfg_fixture(), self.tmp)
        doc = json.loads(self.text(self.p("runtime", "config.json")))
        self.assertEqual(doc["version"], 1)
        local, remote = doc["providers"]
        self.assertEqual(local["base_url"], "http://gateway:8787/p/local")
        self.assertEqual(local["api_key"], "held-by-gateway")
        self.assertEqual(local["models"][0], {"id": "small-model:9b", "input_per_mtok": "0",
                                              "output_per_mtok": "0", "currency": "USD",
                                              "context": 32768, "vision": False, "json_mode": False})
        self.assertEqual(remote["models"][0]["output_per_mtok"], "15.5")
        self.assertEqual(doc["roles"]["escalation"], [{"provider": "remote", "model": "big-model"}])
        self.assertEqual(doc["roles"]["small"], [{"provider": "local", "model": "small-model:9b"}])
        self.assertEqual(len(doc["roles"]["audit"]), 3)
        self.assertEqual(doc["budget"], {"mode": "enforce", "monthly_usd": "20", "hourly_burn_usd": "2"})
        self.assertEqual(doc["identity"], {"name": "crane", "concierge_name": "Concierge"})
        text = self.text(self.p("runtime", "config.json"))
        self.assertNotIn("remote-provider-key", text)

    def test_gateway_json_shape(self):
        E.export(cfg_fixture(), self.tmp)
        with open(self.p("runtime", "gateway.json")) as fh:
            doc = json.load(fh)
        token = self.text(self.p("secrets", "operator.token")).strip()
        self.assertEqual(doc["inbound"], {
            "listen": "0.0.0.0:4001", "upstream": "http://crane:4001",
            "tokens": [{"principal": "operator", "sha256": hashlib.sha256(token.encode()).hexdigest()}]})
        self.assertEqual(doc["providers"]["local"], {
            "wire": "openai", "base_url": "http://host.containers.internal:11434/v1", "key_file": None})
        self.assertEqual(doc["providers"]["remote"]["key_file"], "/secrets/remote.key")
        self.assertEqual(doc["extra_domains"], [".example.org", "api.example.net"])
        self.assertEqual(doc["calls_per_day"], 777)
        text = self.text(self.p("runtime", "gateway.json"))
        self.assertNotIn(token, text)
        self.assertNotIn("remote-provider-key", text)

    def test_crane_env(self):
        E.export(cfg_fixture(), self.tmp)
        env = read_env(self.p("runtime", "crane.env"))
        pw = self.text(self.p("secrets", "pg_password")).strip()
        token = self.text(self.p("secrets", "operator.token")).strip()
        self.assertEqual(env["PORT"], "4001")
        self.assertEqual(env["DATABASE_URL"], f"postgres://crane:{pw}@postgres:5432/crane_events")
        self.assertEqual(env["CRANE_ROUTING_REMOTE_PROFILE"], "local")
        self.assertEqual(env["CRANE_ROUTING_MODE"], "remote_only")
        self.assertEqual(env["VENDOR_BUDGET_AUTOARM_MAX_CALLS"], "1500")
        internal = self.text(self.p("secrets", "gateway_internal.token")).strip()
        self.assertEqual(env["CRANE_OPERATOR_ALLOWED_TOKEN_SHA256"], hashlib.sha256(token.encode()).hexdigest())
        self.assertNotIn("CRANE_TASKS_ALLOWED_TOKENS", env)
        self.assertEqual(env["CRANE_GATEWAY_TOKEN"], internal)
        self.assertEqual(env["CRANE_TRUSTED_ORIGIN_CIDRS"], "")
        self.assertEqual(env["CRANE_CODEACT_ENABLED"], "true")
        self.assertEqual(env["CRANE_SANDBOX_REQUIRE_FENCE"], "true")
        self.assertEqual(env["CRANE_MEMORY_LESSONS"], "on")
        self.assertEqual(env["CRANE_EVOLUTION_MODE"], "enact")
        self.assertNotIn("CRANE_ENGINEER_ENABLED", env)
        self.assertNotIn("remote-provider-key", self.text(self.p("runtime", "crane.env")))

    def test_enabled_channels_and_overrides(self):
        cfg = cfg_fixture()
        cfg["channels"]["engineer"]["enabled"] = True
        cfg["channels"]["mcp"]["enabled"] = True
        cfg["autonomy"]["overrides"] = {"CRANE_EVOLUTION_MODE": "observe"}
        cfg["memory"]["lessons"] = False
        E.export(cfg, self.tmp)
        env = read_env(self.p("runtime", "crane.env"))
        eng = self.text(self.p("secrets", "engineer.token")).strip()
        op = self.text(self.p("secrets", "operator.token")).strip()
        self.assertEqual(env["CRANE_ENGINEER_ENABLED"], "true")
        self.assertEqual(env["CRANE_ENGINEER_ALLOWED_TOKEN_SHA256"], hashlib.sha256(eng.encode()).hexdigest())
        self.assertNotIn("CRANE_ENGINEER_ALLOWED_TOKENS", env)
        self.assertEqual(env["CRANE_MCP_ALLOWED_TOKENS"], op)
        self.assertEqual(env["CRANE_EVOLUTION_MODE"], "observe")
        self.assertEqual(env["CRANE_MEMORY_LESSONS"], "off")
        keys = [line.split("=", 1)[0] for line in self.text(self.p("runtime", "crane.env")).splitlines()
                if "=" in line and not line.startswith("#")]
        self.assertEqual(keys[-1], "CRANE_EVOLUTION_MODE")
        self.assertEqual(len(keys), len(set(keys)))
        gw = json.loads(self.text(self.p("runtime", "gateway.json")))
        self.assertEqual([t["principal"] for t in gw["inbound"]["tokens"]], ["engineer", "operator"])

    def test_telegram_ids_in_both_variables(self):
        cfg = cfg_fixture()
        cfg["channels"]["telegram"].update({"enabled": True, "token_file": "secrets/bot.token",
                                            "operator_ids": [11, 22]})
        with open(self.p("secrets", "bot.token"), "w") as fh:
            fh.write("bot-token-value\n")
        E.export(cfg, self.tmp)
        env = read_env(self.p("runtime", "crane.env"))
        self.assertEqual(env["CRANE_TELEGRAM_OPERATOR_IDS"], "11,22")
        self.assertEqual(env["CRANE_TELEGRAM_ALLOWED_IDS"], "11,22")

    def test_plaintext_tokens_stay_out_of_runtime_files(self):
        E.export(cfg_fixture(), self.tmp)
        op = self.text(self.p("secrets", "operator.token")).strip()
        internal = self.text(self.p("secrets", "gateway_internal.token")).strip()
        self.assertEqual(mode(self.p("secrets", "gateway_internal.token")), 0o600)
        for name in os.listdir(self.p("runtime")):
            text = self.text(self.p("runtime", name))
            self.assertNotIn(op, text, name)
            if name != "crane.env":
                self.assertNotIn(internal, text, name)
        self.assertIn(f"CRANE_GATEWAY_TOKEN={internal}", self.text(self.p("runtime", "crane.env")))
        gw = json.loads(self.text(self.p("runtime", "gateway.json")))
        self.assertEqual(gw["internal_token_sha256"], hashlib.sha256(internal.encode()).hexdigest())
        cfgdoc = json.loads(self.text(self.p("runtime", "config.json")))
        self.assertEqual({p["api_key"] for p in cfgdoc["providers"]}, {"held-by-gateway"})

    def test_deterministic_and_secrets_kept(self):
        E.export(cfg_fixture(), self.tmp)
        first = {n: self.raw(self.p("runtime", n)) for n in os.listdir(self.p("runtime"))}
        token = self.text(self.p("secrets", "operator.token"))
        E.export(cfg_fixture(), self.tmp)
        second = {n: self.raw(self.p("runtime", n)) for n in os.listdir(self.p("runtime"))}
        self.assertEqual(first, second)
        self.assertEqual(self.text(self.p("secrets", "operator.token")), token)

    def test_gateway_json_keeps_inode_and_config_hash_in_env(self):
        E.export(cfg_fixture(), self.tmp)
        ino = os.stat(self.p("runtime", "gateway.json")).st_ino
        env1 = read_env(self.p("runtime", "crane.env"))["CRANE_CONFIG_SHA256"]
        cfg = cfg_fixture()
        cfg["egress"]["gateway_calls_per_day"] = 10
        cfg["providers"][0]["models"][0]["context"] = 4096
        E.export(cfg, self.tmp)
        self.assertEqual(os.stat(self.p("runtime", "gateway.json")).st_ino, ino)
        self.assertEqual(json.loads(self.text(self.p("runtime", "gateway.json")))["calls_per_day"], 10)
        env2 = read_env(self.p("runtime", "crane.env"))["CRANE_CONFIG_SHA256"]
        self.assertNotEqual(env1, env2)
        self.assertEqual(env2, hashlib.sha256(self.raw(self.p("runtime", "config.json"))).hexdigest())

    def test_refuses_invalid_and_writes_nothing(self):
        cfg = cfg_fixture()
        cfg["roles"]["workhorse"] = "nobody/x"
        with self.assertRaises(E.ExportRefused) as ctx:
            E.export(cfg, self.tmp)
        self.assertTrue(ctx.exception.problems)
        self.assertFalse(os.path.exists(self.p("runtime")))
        self.assertFalse(os.path.exists(self.p("secrets", "operator.token")))

    def test_refuses_missing_key_file(self):
        os.unlink(self.p("secrets", "remote.key"))
        with self.assertRaises(E.ExportRefused) as ctx:
            E.export(cfg_fixture(), self.tmp)
        self.assertTrue(any("does not exist" in p for p in ctx.exception.problems))

    def test_password_is_url_quoted(self):
        with open(self.p("secrets", "pg_password"), "w") as fh:
            fh.write("a@b/c:d\n")
        E.export(cfg_fixture(), self.tmp)
        env = read_env(self.p("runtime", "crane.env"))
        self.assertIn("crane:a%40b%2Fc%3Ad@postgres", env["DATABASE_URL"])

    @unittest.skipUnless(HAVE_YAML, "PyYAML not installed")
    def test_main_exit_codes(self):
        cfg = cfg_fixture()
        with open(self.p("crane.yaml"), "w") as fh:
            yaml.safe_dump(cfg, fh)
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            self.assertEqual(E.main(["--workdir", self.tmp]), 0)
        self.assertIn("wrote runtime/crane.env", out.getvalue())
        self.assertNotIn(self.text(self.p("secrets", "operator.token")).strip(), out.getvalue())
        cfg["roles"]["workhorse"] = None
        with open(self.p("crane.yaml"), "w") as fh:
            yaml.safe_dump(cfg, fh)
        with redirect_stdout(io.StringIO()), redirect_stderr(err):
            self.assertEqual(E.main(["--workdir", self.tmp]), 1)
        self.assertIn("roles.workhorse", err.getvalue())


if __name__ == "__main__":
    unittest.main()
