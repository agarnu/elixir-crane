# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Tests for wizard.py: scripted (non-interactive) and interactive runs against a local
fake model server, re-runs that keep unknown keys, Ctrl-C safety, and the key red
control (a planted sentinel key never reaches crane.yaml, stdout or an error)."""
import os
import shutil
import stat
import sys
import tempfile
import unittest

try:
    import yaml
    HAVE_YAML = True
except ImportError:  # pragma: no cover
    HAVE_YAML = False

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_providers import SENTINEL, FakeServer  # noqa: E402

from crane_cli import wizard as W  # noqa: E402

try:
    from crane_cli import config as C
except ImportError:
    C = None


class Capture:
    """A scripted terminal: answers prompts by substring, records everything shown."""

    def __init__(self, answers=None, secrets=None, interrupt_on=None):
        self.answers = list((answers or {}).items())
        self.secrets = list(secrets or [])
        self.interrupt_on = interrupt_on
        self.out = []
        self.prompts = []
        self.calls = 0

    def _input(self, prompt):
        self.calls += 1
        if self.calls > 300:
            raise AssertionError("wizard loops: " + " | ".join(self.prompts[-5:]))
        self.prompts.append(prompt)
        self.out.append(prompt)
        if self.interrupt_on and self.interrupt_on in prompt:
            raise KeyboardInterrupt
        for k, v in self.answers:
            if k in prompt:
                return v
        return ""

    def _secret(self, prompt):
        self.prompts.append(prompt)
        self.out.append(prompt)
        return self.secrets.pop(0) if self.secrets else ""

    def ui(self):
        return W.UI(self._input, self._secret, self.out.append)

    def text(self):
        return "\n".join(self.out)


@unittest.skipUnless(HAVE_YAML, "PyYAML not installed")
class Base(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.mkdtemp()
        self.cfg_path = os.path.join(self.d, "crane.yaml")

    def tearDown(self):
        shutil.rmtree(self.d)

    def all_files_text(self):
        chunks = []
        for root, _, files in os.walk(self.d):
            for f in files:
                p = os.path.join(root, f)
                if os.path.relpath(p, self.d).startswith(os.path.join("secrets", "")):
                    continue
                with open(p, encoding="utf-8", errors="replace") as fh:
                    chunks.append(fh.read())
        return "\n".join(chunks)

    def load(self):
        with open(self.cfg_path, encoding="utf-8") as fh:
            return yaml.safe_load(fh)


class NonInteractiveTests(Base):
    def test_scripted_setup_with_key_red_control(self):
        keyfile = os.path.join(self.d, "downloaded-key.txt")
        with open(keyfile, "w") as fh:
            fh.write(SENTINEL + "\n")
        cap = Capture()
        with FakeServer(require_key=SENTINEL, models=[{"id": "m-small", "context_length": 65536},
                                                      {"id": "m-big", "context_length": 131072}]) as srv:
            rc = W.main(["setup", "--config", self.cfg_path, "--non-interactive",
                         "--provider", f"id=hosted,wire=openai,base_url={srv.url},key_file={keyfile}",
                         "--model", "hosted/m-small=0.1/0.4", "--model", "hosted/m-big=2/8/EUR",
                         "--discover", "--suggest-roles", "--budget-monthly-usd", "35",
                         "--autonomy", "observe", "--lessons", "off", "--yes"], ui=cap.ui())
        self.assertEqual(rc, 0, cap.text())
        cfg = self.load()
        p = cfg["providers"][0]
        self.assertEqual(p["key_file"], "secrets/hosted.key")
        self.assertEqual(p["models"][0]["context"], 65536, "context filled from the live listing")
        self.assertEqual(p["models"][1]["currency"], "EUR")
        self.assertEqual(cfg["roles"]["workhorse"], "hosted/m-small")
        self.assertEqual(cfg["roles"]["escalation"], "hosted/m-big")
        self.assertEqual(cfg["budget"]["monthly_usd"], 35)
        self.assertEqual(cfg["autonomy"]["preset"], "observe")
        self.assertIs(cfg["memory"]["lessons"], False)
        kp = os.path.join(self.d, "secrets", "hosted.key")
        self.assertEqual(stat.S_IMODE(os.stat(kp).st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(os.stat(os.path.join(self.d, "secrets")).st_mode), 0o700)
        with open(kp) as fh:
            self.assertEqual(fh.read().strip(), SENTINEL)
        for n in ("operator.token", "pg_password", "release_cookie"):
            self.assertTrue(os.path.exists(os.path.join(self.d, "secrets", n)), n)
        # red control: the key appears nowhere but its own file
        os.remove(keyfile)
        self.assertNotIn(SENTINEL, self.all_files_text())
        self.assertNotIn(SENTINEL, cap.text())
        if C is not None:
            self.assertEqual(C.validate(C.load(self.cfg_path), check_files=True, base_dir=self.d), [])

    def test_dry_run_writes_nothing(self):
        cap = Capture()
        rc = W.main(["--config", self.cfg_path, "--non-interactive", "--no-hints",
                     "--provider", "id=local,preset=ollama", "--model", "local/gpt-oss:20b=0/0",
                     "--role", "workhorse=local/gpt-oss:20b"], ui=cap.ui())
        self.assertEqual(rc, 0, cap.text())
        self.assertIn("Dry run", cap.text())
        self.assertEqual(os.listdir(self.d), [])

    @unittest.skipIf(C is None, "config.py not available")
    def test_invalid_config_is_refused(self):
        cap = Capture()
        rc = W.main(["--config", self.cfg_path, "--non-interactive", "--provider", "id=local,preset=ollama",
                     "--model", "local/a=0/0", "--role", "workhorse=local/does-not-exist", "--yes"], ui=cap.ui())
        self.assertEqual(rc, 2)
        self.assertIn("Not written", cap.text())
        self.assertFalse(os.path.exists(self.cfg_path))

    def test_rerun_keeps_values_and_unknown_keys(self):
        W.main(["--config", self.cfg_path, "--non-interactive", "--provider", "id=local,preset=ollama",
                "--model", "local/gpt-oss:20b=0/0", "--role", "workhorse=local/gpt-oss:20b",
                "--budget-monthly-usd", "12", "--yes"], ui=Capture().ui())
        cfg = self.load()
        cfg["my_future_key"] = {"keep": "me"}
        cfg["budget"]["experimental"] = 3
        with open(self.cfg_path, "w") as fh:
            yaml.safe_dump(cfg, fh)
        with open(self.cfg_path, "rb") as fh:
            before = fh.read()
        cap = Capture()
        rc = W.main(["--config", self.cfg_path, "--non-interactive", "--autonomy", "full", "--yes"], ui=cap.ui())
        if C is not None:
            # validate() reports unknown keys; a scripted run refuses rather than drop them.
            self.assertEqual(rc, 2)
            self.assertIn("my_future_key", cap.text())
            with open(self.cfg_path, "rb") as fh:
                self.assertEqual(fh.read(), before)
            # Interactively the user may write anyway: the keys survive, values are kept.
            cap = Capture(answers={"[a]dd another": "c", "[k]eep": "k", "Autonomy": "full",
                                   "Write it anyway": "y", "Write crane.yaml": "y"})
            rc = W.main(["--config", self.cfg_path], ui=cap.ui())
        self.assertEqual(rc, 0, cap.text()[-2000:])
        cfg2 = self.load()
        self.assertEqual(cfg2["my_future_key"], {"keep": "me"})
        self.assertEqual(cfg2["budget"]["experimental"], 3)
        self.assertEqual(cfg2["budget"]["monthly_usd"], 12)
        self.assertEqual(cfg2["autonomy"]["preset"], "full")
        self.assertEqual(cfg2["providers"][0]["models"][0]["id"], "gpt-oss:20b")


class InteractiveTests(Base):
    def answers(self, url):
        return {
            "Number [1]": "0",                   # other endpoint
            "Wire": "openai",
            "A short id": "mylocal",
            "Base URL": url,
            "Does it need a key": "n",
            "Which models": "all",
            "Probe the": "y",
            "Check image input": "n",
            "[a]dd another": "c",
            "Accept these roles": "y",
            "Monthly budget": "15",
            "Autonomy": "guided",
            "Write crane.yaml": "y",
        }

    def test_interactive_happy_path_with_key(self):
        cap = Capture(answers=self.answers("PLACEHOLDER"), secrets=[SENTINEL])
        with FakeServer(require_key=SENTINEL, models=[{"id": "small:8b", "max_model_len": 32768},
                                                      {"id": "big:32b", "max_model_len": 65536},
                                                      {"id": "nomic-embed-text:latest"}]) as srv:
            cap.answers = [(k, srv.url if v == "PLACEHOLDER" else v) for k, v in cap.answers]
            rc = W.main(["--config", self.cfg_path], ui=cap.ui())
        self.assertEqual(rc, 0, cap.text()[-3000:])
        t = cap.text()
        self.assertIn("Nothing leaves this machine during setup except requests to the model endpoints",
                      " ".join(t.split()))
        self.assertIn("crane refuses to call a model it cannot price", t)
        self.assertIn("why:", t)
        self.assertIn("PASS", t, "the live probe ran")
        cfg = self.load()
        p = cfg["providers"][0]
        self.assertEqual(p["id"], "mylocal")
        self.assertEqual(p["key_file"], "secrets/mylocal.key")
        ids = [m["id"] for m in p["models"]]
        self.assertEqual(ids, ["small:8b", "big:32b"], "the embedding model is not offered")
        self.assertTrue(all(m["input_per_mtok"] == 0 for m in p["models"]))
        self.assertEqual(cfg["roles"]["workhorse"], "mylocal/small:8b")
        self.assertEqual(cfg["roles"]["stronger"], "mylocal/big:32b")
        self.assertEqual(cfg["budget"]["monthly_usd"], 15)
        self.assertTrue(p["models"][0].get("json_mode"), "json_mode recorded from the probe")
        # red control
        self.assertNotIn(SENTINEL, self.all_files_text())
        self.assertNotIn(SENTINEL, t)
        if C is not None:
            self.assertEqual(C.validate(C.load(self.cfg_path), check_files=True, base_dir=self.d), [])

    def test_hint_price_is_prefilled_labelled_and_editable(self):
        a = self.answers("PLACEHOLDER")
        a["Probe the"] = "n"
        a["price per million"] = "0.8/4.6"   # the user edits the pre-filled value
        cap = Capture(answers=a)
        with FakeServer(models=[{"id": "gpt-5.4-mini"}]) as srv:
            cap.answers = [(k, srv.url if v == "PLACEHOLDER" else v) for k, v in cap.answers]
            rc = W.main(["--config", self.cfg_path], ui=cap.ui())
        self.assertEqual(rc, 0, cap.text()[-2000:])
        t = " ".join(cap.text().split())
        self.assertIn("pre-filled from the hints table (as of 2026-12)", t)
        self.assertIn("Hints age", t)
        self.assertIn("gpt-5.4-mini: 0.75 / 4.5 USD per million tokens (in / out), from shipped hints, as of 2026-12", t)
        self.assertTrue(any("[0.75/4.5/USD]" in p for p in cap.prompts), "shown as the editable default")
        m = self.load()["providers"][0]["models"][0]
        self.assertEqual((m["input_per_mtok"], m["output_per_mtok"]), (0.8, 4.6))

    def test_wrong_key_error_never_shows_the_key(self):
        a = self.answers("PLACEHOLDER")
        a["[r]etry"] = "s"   # skip after the auth failure
        a["[a]dd another"] = "c"
        cap = Capture(answers=a, secrets=[SENTINEL], interrupt_on="No provider yet")
        with FakeServer(require_key="the-right-key", echo_auth_on_401=True) as srv:
            cap.answers = [(k, srv.url if v == "PLACEHOLDER" else v) for k, v in cap.answers]
            # After skipping, the wizard asks again for a provider; interrupt there.
            cap.interrupt_on = "Number"
            seen = []
            orig = cap._input

            def counting(prompt):
                if prompt.startswith("Number ["):
                    seen.append(prompt)
                    if len(seen) == 2:
                        raise KeyboardInterrupt
                    return "0"
                return orig(prompt)
            cap._input = counting
            rc = W.main(["--config", self.cfg_path], ui=cap.ui())
        self.assertEqual(rc, 130)
        t = cap.text()
        self.assertIn("auth", t)
        self.assertNotIn(SENTINEL, t)
        self.assertNotIn(SENTINEL[3:15], t)
        self.assertFalse(os.path.exists(self.cfg_path))

    def test_ctrl_c_leaves_existing_file_untouched(self):
        W.main(["--config", self.cfg_path, "--non-interactive", "--provider", "id=local,preset=ollama",
                "--model", "local/gpt-oss:20b=0/0", "--role", "workhorse=local/gpt-oss:20b", "--yes"],
               ui=Capture().ui())
        with open(self.cfg_path, "rb") as fh:
            before = fh.read()
        cap = Capture(answers={"[a]dd another": "c", "[k]eep": "k"}, interrupt_on="Monthly budget")
        rc = W.main(["--config", self.cfg_path], ui=cap.ui())
        self.assertEqual(rc, 130)
        self.assertIn("unchanged", cap.text())
        with open(self.cfg_path, "rb") as fh:
            self.assertEqual(fh.read(), before)
        self.assertFalse([f for f in os.listdir(self.d) if ".tmp" in f])

    def test_rerun_shows_current_values_as_defaults(self):
        W.main(["--config", self.cfg_path, "--non-interactive", "--provider", "id=local,preset=ollama",
                "--model", "local/gpt-oss:20b=0/0", "--role", "workhorse=local/gpt-oss:20b",
                "--budget-monthly-usd", "42", "--autonomy", "observe", "--yes"], ui=Capture().ui())
        cap = Capture(answers={"[a]dd another": "c", "[k]eep": "k", "Write crane.yaml": "y"})
        rc = W.main(["--config", self.cfg_path], ui=cap.ui())
        self.assertEqual(rc, 0, cap.text()[-2000:])
        self.assertTrue(any("Monthly budget" in p and "[42]" in p for p in cap.prompts))
        self.assertTrue(any(p.startswith("Autonomy") and "[observe]" in p for p in cap.prompts))
        cfg = self.load()
        self.assertEqual(cfg["budget"]["monthly_usd"], 42)
        self.assertEqual(cfg["autonomy"]["preset"], "observe")


class HelperTests(unittest.TestCase):
    def test_parse_selection(self):
        self.assertEqual(W.parse_selection("1,3-4", 5), [0, 2, 3])
        with self.assertRaises(ValueError):
            W.parse_selection("9", 3)

    def test_unique_id(self):
        self.assertEqual(W._unique_id("ollama", ["ollama"]), "ollama_2")
        self.assertEqual(W._unique_id("Gateway", []), "gateway_2")

    def test_autonomy_wording_present(self):
        self.assertIn("record-only", W.AUTONOMY_TEXT["guided"])
        self.assertIn("changes nothing", W.AUTONOMY_TEXT["observe"])
        self.assertIn("code changes still stay record-only", W.AUTONOMY_TEXT["full"])


if __name__ == "__main__":
    unittest.main()
