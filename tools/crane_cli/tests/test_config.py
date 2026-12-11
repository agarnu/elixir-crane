# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""crane.yaml schema: defaults, validation rules, role fallbacks, autonomy switches."""

import copy
import os
import shutil
import tempfile
import unittest

from crane_cli import config as C

try:
    import yaml  # noqa: F401
    HAVE_YAML = True
except ImportError:  # pragma: no cover
    HAVE_YAML = False


def minimal():
    return C.with_defaults({
        "providers": [{
            "id": "local", "wire": "openai", "base_url": "http://host.containers.internal:11434/v1",
            "key_file": None,
            "models": [{"id": "small-model:9b", "input_per_mtok": 0, "output_per_mtok": 0,
                        "currency": "USD"}],
        }],
        "roles": {"workhorse": "local/small-model:9b"},
    })


def two_providers():
    cfg = minimal()
    cfg["providers"].append({
        "id": "router", "wire": "openai", "base_url": "https://api.example.com/v1",
        "key_file": "secrets/router.key",
        "models": [{"id": "vendor/big-model", "input_per_mtok": 0.5, "output_per_mtok": "1.25",
                    "currency": "EUR", "vision": True, "context": 128000}],
    })
    return cfg


class ValidateTest(unittest.TestCase):
    def assertProblem(self, cfg, fragment, **kw):
        problems = C.validate(cfg, **kw)
        self.assertTrue(any(fragment in p for p in problems), f"{fragment!r} not in {problems}")

    def test_minimal_is_valid(self):
        self.assertEqual(C.validate(minimal()), [])
        self.assertEqual(C.validate(two_providers()), [])

    def test_no_providers(self):
        cfg = minimal()
        cfg["providers"] = []
        self.assertProblem(cfg, "at least one provider")

    def test_provider_ids(self):
        for bad in ("Local", "1x", "a-b", "gateway", "default", "x" * 32):
            cfg = minimal()
            cfg["providers"][0]["id"] = bad
            cfg["roles"]["workhorse"] = f"{bad}/small-model:9b"
            self.assertTrue(C.validate(cfg), bad)
        cfg = two_providers()
        cfg["providers"][1]["id"] = "local"
        self.assertProblem(cfg, "duplicate provider id")

    def test_wire_and_base_url(self):
        cfg = minimal()
        cfg["providers"][0]["wire"] = "grpc"
        self.assertProblem(cfg, "wire must be one of")
        for url, frag in (("ftp://x/v1", "http"), ("http://x/v1/chat/completions", "stop before"),
                          ("http://x/v1/messages/", "stop before"), ("http://u:p@x/v1", "credentials"),
                          ("", "required")):
            cfg = minimal()
            cfg["providers"][0]["base_url"] = url
            self.assertProblem(cfg, frag)

    def test_models_must_be_priced(self):
        for key, value, frag in (("input_per_mtok", -1, "input_per_mtok"),
                                 ("output_per_mtok", "free", "output_per_mtok"),
                                 ("input_per_mtok", True, "input_per_mtok"),
                                 ("currency", "GBP", "currency"),
                                 ("context", 0, "context"),
                                 ("vision", "yes", "vision")):
            cfg = minimal()
            cfg["providers"][0]["models"][0][key] = value
            self.assertProblem(cfg, frag)
        cfg = minimal()
        del cfg["providers"][0]["models"][0]["output_per_mtok"]
        self.assertProblem(cfg, "output_per_mtok")

    def test_role_refs_split_on_first_slash(self):
        cfg = two_providers()
        cfg["roles"]["stronger"] = "router/vendor/big-model"
        self.assertEqual(C.validate(cfg), [])
        cfg["roles"]["stronger"] = "router/vendor"
        self.assertProblem(cfg, "names no configured")
        cfg["roles"]["stronger"] = "nobody/x"
        self.assertProblem(cfg, "names no configured")
        cfg["roles"]["stronger"] = "noslash"
        self.assertProblem(cfg, "<provider-id>/<model-id>")

    def test_workhorse_required(self):
        cfg = minimal()
        cfg["roles"]["workhorse"] = None
        self.assertProblem(cfg, "roles.workhorse: required")

    def test_vision_role_needs_vision_model(self):
        cfg = two_providers()
        cfg["roles"]["vision"] = "local/small-model:9b"
        self.assertProblem(cfg, "not marked vision")
        cfg["roles"]["vision"] = "router/vendor/big-model"
        self.assertEqual(C.validate(cfg), [])

    def test_audit_refs(self):
        cfg = two_providers()
        cfg["roles"]["audit"] = ["local/small-model:9b", "router/missing"]
        self.assertProblem(cfg, "roles.audit[1]")

    def test_key_file_checked_only_when_asked(self):
        cfg = two_providers()
        self.assertEqual(C.validate(cfg), [])
        tmp = tempfile.mkdtemp()
        try:
            self.assertProblem(cfg, "does not exist", check_files=True, base_dir=tmp)
            os.makedirs(os.path.join(tmp, "secrets"))
            open(os.path.join(tmp, "secrets", "router.key"), "w").close()
            self.assertEqual(C.validate(cfg, check_files=True, base_dir=tmp), [])
        finally:
            shutil.rmtree(tmp)

    def test_key_file_must_be_in_secrets(self):
        for bad in ("/etc/passwd", "secrets/../x", "other/x.key", "secrets/sub/x.key"):
            cfg = two_providers()
            cfg["providers"][1]["key_file"] = bad
            self.assertProblem(cfg, "inside secrets/")

    def test_budget_numbers_positive(self):
        for key, value in (("monthly_usd", 0), ("hourly_burn_usd", -2), ("calls_per_2h", 0),
                           ("calls_per_2h", 1.5), ("mode", "yolo")):
            cfg = minimal()
            cfg["budget"][key] = value
            self.assertProblem(cfg, f"budget.{key}")

    def test_autonomy(self):
        cfg = minimal()
        cfg["autonomy"]["preset"] = "max"
        self.assertProblem(cfg, "autonomy.preset")
        cfg = minimal()
        cfg["autonomy"]["overrides"] = {"CRANE_EVOLUTION_MODE": "observe", "PATH": "/tmp"}
        self.assertProblem(cfg, "'PATH' is not an autonomy switch")

    def test_unknown_keys_reported(self):
        cfg = minimal()
        cfg["budgets"] = {}
        self.assertProblem(cfg, "unknown top-level key 'budgets'")
        cfg = minimal()
        cfg["egress"]["extra_domain"] = []
        self.assertProblem(cfg, "egress: unknown key 'extra_domain'")

    def test_egress_and_channels(self):
        cfg = minimal()
        cfg["egress"]["extra_domains"] = ["Example.com"]
        self.assertProblem(cfg, "extra_domains")
        cfg = minimal()
        cfg["egress"]["extra_domains"] = ["api.example.com", ".example.org"]
        self.assertEqual(C.validate(cfg), [])
        cfg = minimal()
        cfg["channels"]["http_port"] = 70000
        self.assertProblem(cfg, "http_port")
        cfg = minimal()
        cfg["channels"]["telegram"] = {"enabled": True, "token_file": None, "operator_ids": []}
        self.assertProblem(cfg, "token_file: required")
        self.assertProblem(cfg, "operator_ids")

    def test_version(self):
        cfg = minimal()
        cfg["version"] = 2
        self.assertProblem(cfg, "version")


class ResolveTest(unittest.TestCase):
    def test_fallbacks(self):
        r = C.resolve_roles(minimal())
        one = [{"provider": "local", "model": "small-model:9b"}]
        self.assertEqual(r["workhorse"], one)
        self.assertEqual(r["stronger"], one)
        self.assertEqual(r["escalation"], one)
        self.assertEqual(r["small"], one)
        self.assertEqual(r["vision"], [])
        self.assertEqual(r["audit"], one * 3)

    def test_escalation_follows_stronger(self):
        cfg = two_providers()
        cfg["roles"]["stronger"] = "router/vendor/big-model"
        r = C.resolve_roles(cfg)
        big = [{"provider": "router", "model": "vendor/big-model"}]
        self.assertEqual(r["escalation"], big)
        self.assertEqual(r["audit"], big * 3)
        self.assertEqual(r["small"], [{"provider": "local", "model": "small-model:9b"}])


class AutonomyTest(unittest.TestCase):
    def test_table_shape(self):
        self.assertEqual(len(C.AUTONOMY_SWITCHES), 14)
        self.assertEqual(set(C.AUTONOMY_PRESETS), {"observe", "guided", "full"})

    def test_guided_default(self):
        env = C.autonomy_env(minimal())
        self.assertEqual(env["CRANE_EVOLUTION_MODE"], "enact")
        self.assertEqual(env["CRANE_EVOLUTION_DOORS_OBSERVE"], "soul,form,experiment,code,spawn")
        self.assertEqual(env["CRANE_CURIOSITY_MODE"], "active")
        self.assertEqual(len(env), 14)

    def test_observe_unset_and_empty(self):
        cfg = minimal()
        cfg["autonomy"]["preset"] = "observe"
        env = C.autonomy_env(cfg)
        self.assertNotIn("CRANE_EVOLUTION_DOORS_OBSERVE", env)
        self.assertEqual(env["CRANE_TRACE_ACTIVATION_KINDS"], "")
        self.assertEqual(env["CRANE_TRACE_ENACT_SEARCH_TIERS"], "false")

    def test_overrides_win_and_come_last(self):
        cfg = minimal()
        cfg["autonomy"]["preset"] = "full"
        cfg["autonomy"]["overrides"] = {"CRANE_EVOLUTION_MODE": "observe", "CRANE_WAKE_MODE": None,
                                        "CRANE_TRACE_ENACT_SEARCH_TIERS": False}
        env = C.autonomy_env(cfg)
        self.assertEqual(env["CRANE_EVOLUTION_MODE"], "observe")
        self.assertNotIn("CRANE_WAKE_MODE", env)
        self.assertEqual(env["CRANE_TRACE_ENACT_SEARCH_TIERS"], "false")
        self.assertEqual(list(env)[-2:], ["CRANE_EVOLUTION_MODE", "CRANE_TRACE_ENACT_SEARCH_TIERS"])


@unittest.skipUnless(HAVE_YAML, "PyYAML not installed")
class LoadTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.tmp)

    def write(self, text):
        path = os.path.join(self.tmp, "crane.yaml")
        with open(path, "w") as fh:
            fh.write(text)
        return path

    def test_defaults_merged(self):
        cfg = C.load(self.write("version: 1\nbudget:\n  monthly_usd: 50\n"))
        self.assertEqual(cfg["budget"]["monthly_usd"], 50)
        self.assertEqual(cfg["budget"]["mode"], "enforce")
        self.assertEqual(cfg["channels"]["http_port"], 4001)

    def test_defaults_not_mutated(self):
        before = copy.deepcopy(C.DEFAULTS)
        cfg = C.load(self.write("channels:\n  engineer: {enabled: true}\n"))
        cfg["roles"]["audit"].append("x")
        self.assertEqual(C.DEFAULTS, before)

    def test_errors(self):
        with self.assertRaises(C.ConfigError):
            C.load(os.path.join(self.tmp, "absent.yaml"))
        with self.assertRaises(C.ConfigError):
            C.load(self.write("- a list\n"))
        with self.assertRaises(C.ConfigError):
            C.load(self.write("a: [unclosed\n"))
        with self.assertRaises(C.ConfigError):
            C.load(self.write("!!python/object:os.system {}\n"))

    def test_empty_file_is_defaults(self):
        cfg = C.load(self.write(""))
        self.assertEqual(cfg["autonomy"]["preset"], "guided")


class DecimalTest(unittest.TestCase):
    def test_to_decimal_string(self):
        self.assertEqual(C.to_decimal_string(0), "0")
        self.assertEqual(C.to_decimal_string(20), "20")
        self.assertEqual(C.to_decimal_string(2.0), "2")
        self.assertEqual(C.to_decimal_string(0.15), "0.15")
        self.assertEqual(C.to_decimal_string("1.250"), "1.25")


if __name__ == "__main__":
    unittest.main()
