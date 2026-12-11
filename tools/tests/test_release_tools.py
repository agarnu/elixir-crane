# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Unit tests for the release tools: literal_gate, release_ready, add_license_headers and
make_public_history. Every test builds a throwaway tree; nothing touches the network or
this repository's files.

Planted host paths, dates, tracker numbers, session labels and credential shapes are
assembled from fragments, so this file itself stays green under the gate and the
credential scan it tests. The listed name used here is a made-up word that is on no list.
"""
import contextlib
import io
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
TOOLS = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
REPO = os.path.dirname(TOOLS)
sys.path.insert(0, TOOLS)

import add_license_headers as alh  # noqa: E402
import literal_gate as gate  # noqa: E402
import release_ready as rr  # noqa: E402

GATE = os.path.join(TOOLS, "literal_gate.py")
NAME = "zorblax"          # a made-up listed word for these tests
SURNAME = "quentaro"
HOST_PATH = "/run/" + "media/someone/disk"
TRACKER = "#" + "4321"
DATE = "20" + "99-01-31"
LABEL = "example-run-" + "1129"
MODEL = "claude-" + "opus-5"


def clean_env():
    """No private lists picked up from the caller's environment, no bytecode."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(("CRANE_RELEASE_", "GIT_"))}
    env["PYTHONDONTWRITEBYTECODE"] = "1"
    return env


def read(path):
    with open(path, encoding="utf-8") as fh:
        return fh.read()


def quiet():
    return contextlib.redirect_stdout(io.StringIO())


def write(root, rel, content):
    path = os.path.join(root, rel)
    os.makedirs(os.path.dirname(path) or root, exist_ok=True)
    mode = "wb" if isinstance(content, bytes) else "w"
    with open(path, mode, **({} if mode == "wb" else {"encoding": "utf-8"})) as fh:
        fh.write(content)
    return path


class TempTree(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="release-tools-tree-")
        self.lists = tempfile.mkdtemp(prefix="release-tools-lists-")
        self.names = write(self.lists, "names.txt", "# test list\n%s\n%s\n" % (NAME, SURNAME))

    def tearDown(self):
        shutil.rmtree(self.root, ignore_errors=True)
        shutil.rmtree(self.lists, ignore_errors=True)

    def scan(self, patterns=()):
        return gate.scan(self.root, gate.load_hashes(self.names), patterns)

    def run_gate(self, *args):
        return subprocess.run([sys.executable, GATE, "--root", self.root] + list(args),
                              capture_output=True, text=True, env=clean_env())


class GateRegexClasses(TempTree):
    CASES = [
        ("host-path", "lib/crane/a.ex", "@root \"%s\"" % HOST_PATH),
        ("host-path", "docs/a.md", "see %s" % HOST_PATH),
        ("tracker-number", "lib/crane/a.ex", "# fixed in %s" % TRACKER),
        ("tracker-number", "docs/a.md", "fixed in %s" % TRACKER),
        ("incident-date", "lib/crane/a.ex", "# seen on %s" % DATE),
        ("incident-date", "README.md", "seen on %s" % DATE),
        ("session-label", "docs/a.md", "measured in %s" % LABEL),
        ("model-id", "lib/crane/a.ex", "@model \"%s\"" % MODEL),
        ("model-id", "config/runtime.exs", "model: \"deepseek\""),
        ("model-id", "c_src/a.c", "/* mistral-large */"),
        ("model-id", "rel/env.sh.eex", "MODEL=gemini-2.5-pro"),
        ("model-id", "priv/a.json", "{\"m\": \"grok-4\"}"),
        ("model-id", "lib/crane/b.ex", "\"claude-3-haiku\""),
    ]

    def test_model_family_words_alone_are_not_ids(self):
        write(self.root, "lib/crane/a.ex", "# gemini- mistral grok\n")
        self.assertEqual(self.scan()[0], [])

    def test_each_class_red_on_planted_line_and_green_without(self):
        for cls, rel, line in self.CASES:
            with self.subTest(cls=cls, rel=rel):
                write(self.root, rel, "first line\n%s\nlast line\n" % line)
                hits, _ = self.scan()
                self.assertIn((cls, 2), {(h["class"], h["line"]) for h in hits if h["path"] == rel})
                write(self.root, rel, "first line\nlast line\n")
                hits, _ = self.scan()
                self.assertEqual([h for h in hits if h["path"] == rel], [])

    def test_a_quoted_tracker_number_trips_too(self):
        write(self.root, "lib/crane/a.ex", '@evidence ["#' + '4321"]\n')
        self.assertEqual([h["class"] for h in self.scan()[0]], ["tracker-number"])

    def test_a_date_inside_a_timestamp_trips(self):
        write(self.root, "lib/crane/a.ex", '@since "2099-02-' + '01T00:00:00Z"\n')
        self.assertEqual([h["class"] for h in self.scan()[0]], ["incident-date"])

    def test_dates_allowed_where_listed_and_api_version_anywhere(self):
        for rel in ("CHANGELOG.md", "CITATION.cff", "tools/crane_cli/data/x.json", "docs/PROVIDERS.md"):
            write(self.root, rel, "date-released: %s\n" % DATE)
        write(self.root, "lib/crane/wire.ex", "@api_version \"2023-06-01\"\n")
        self.assertEqual(self.scan()[0], [])

    def test_model_ids_legitimate_outside_roots_and_in_the_embedding_server(self):
        for rel in ("docs/models.md", "deploy/x.yaml", "config/crane.example.yaml",
                    "tools/crane_cli/x.py", "lib/crane/embedding_server.ex"):
            write(self.root, rel, "model: %s\n" % MODEL)
        self.assertEqual(self.scan()[0], [])

    def test_skipped_and_scanned_directories(self):
        for rel in ("test/gate_fixtures/x.txt", "tools/tests/gate_fixtures/x.txt", "_build/x.ex",
                    "deps/x/a.ex", "runtime/x.txt", "secrets/x.txt", "crane.yaml"):
            write(self.root, rel, "%s\n" % HOST_PATH)
        self.assertEqual(self.scan()[0], [])
        write(self.root, "lib/crane/runtime/x.ex", "%s\n" % HOST_PATH)
        self.assertEqual([h["path"] for h in self.scan()[0]], ["lib/crane/runtime/x.ex"])

    def test_unknown_extension_text_is_scanned(self):
        write(self.root, "deploy/thing.newext", "%s\n" % HOST_PATH)
        self.assertEqual([h["class"] for h in self.scan()[0]], ["host-path"])


class GateNames(TempTree):
    FORMS = {
        "plain": "@who \"%s\"" % NAME,
        "snake": "foo_%s_bar" % NAME,
        "kebab": "foo-%s-bar" % NAME,
        "upper-snake": "%s_TOKEN" % NAME.upper(),
        "camel": "Foo%sBar" % NAME.capitalize(),
        "lower-camel": "foo%sBar" % NAME.capitalize(),
        "accent": "zörblax",
        "accent-decomposed": "zörblax",
    }

    def test_underscore_and_hyphen_split_by_the_word_regex(self):
        self.assertEqual(gate.WORD.findall(("foo_%s-bar" % NAME).lower()), ["foo", NAME, "bar"])

    def test_every_form_trips_on_its_own_line(self):
        forms = list(self.FORMS.items())
        write(self.root, "lib/crane/a.ex", "\n".join(line for _, line in forms) + "\n")
        lines = {h["line"] for h in self.scan()[0] if h["class"] == "deployment-name"}
        for i, (form, _) in enumerate(forms, 1):
            with self.subTest(form=form):
                self.assertIn(i, lines)

    def test_word_inside_a_longer_word_is_not_a_hit(self):
        write(self.root, "lib/crane/a.ex", "%ses %sian\n" % (NAME, NAME))
        self.assertEqual(self.scan()[0], [])

    def test_holder_exempt_only_in_attribution_files(self):
        holder = "%s %s" % (NAME.capitalize(), SURNAME.capitalize())
        write(self.root, "NOTICE", "elixir-crane\nCopyright (C) 2026 %s <noreply@example.org>\n" % holder)
        write(self.root, "LICENSE", "GNU AFFERO GENERAL PUBLIC LICENSE\nheld by %s\n" % holder)
        write(self.root, "CITATION.cff", "authors:\n  - family-names: %s\n    given-names: %s\n"
              % (SURNAME.capitalize(), NAME.capitalize()))
        write(self.root, "README.md", "by %s\n" % holder)
        write(self.root, "lib/crane/a.ex", "# %s\n" % NAME)
        paths = {h["path"] for h in self.scan()[0]}
        self.assertEqual(paths, {"README.md", "lib/crane/a.ex"})

    def test_holder_line_forms(self):
        for line, want in [("Copyright (c) 2026 Ann Example", "Ann Example"),
                           ("Copyright (C) 2025-2026 Ann Example <noreply@example.org>", "Ann Example"),
                           ("Copyright (C) 2026 Ann Example, https://example.org", "Ann Example")]:
            with self.subTest(line=line):
                write(self.root, "NOTICE", "x\n%s\n" % line)
                self.assertEqual(gate.holder_name(self.root), want)

    def test_holder_read_from_license_when_no_notice(self):
        write(self.root, "LICENSE", "Copyright (C) 2026 Ann Example\n")
        self.assertEqual(gate.holder_name(self.root), "Ann Example")


class GatePatternsAndReporting(TempTree):
    def test_patterns_file_hit_reported_with_its_class(self):
        pfile = write(self.lists, "patterns.txt", "# comment\n\nsecret-word\tfrob\\d+\n")
        write(self.root, "docs/a.md", "a FROB12 here\n")
        write(self.root, "mix.exs", "frob7\n")
        r = self.run_gate("--names-file", self.names, "--patterns-file", pfile)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("docs/a.md:1: secret-word 'FROB12'", r.stdout)
        self.assertIn("mix.exs:1: secret-word 'frob7'", r.stdout)

    def test_malformed_patterns_line_is_a_hard_error(self):
        for body in ("no tab here\n", "cls\t(unclosed\n", "cls\tx*\n", "Bad Class\tx\n", "host-path\tx\n"):
            with self.subTest(body=body):
                pfile = write(self.lists, "patterns.txt", body)
                r = self.run_gate("--patterns-file", pfile)
                self.assertEqual(r.returncode, 2, r.stdout + r.stderr)
                self.assertIn("patterns file line 1", r.stderr)

    def test_missing_list_file_is_a_hard_error(self):
        r = self.run_gate("--names-file", os.path.join(self.lists, "absent.txt"))
        self.assertEqual(r.returncode, 2)

    def test_undecodable_file_is_reported(self):
        write(self.root, "priv/blob.bin", b"\xff\xfe\x00\x01")
        write(self.root, "priv/latin.txt", b"caf\xe9\n")
        r = self.run_gate()
        self.assertIn("unscanned-binary (2", r.stdout)
        self.assertIn("priv/blob.bin", r.stdout)
        self.assertIn("priv/latin.txt", r.stdout)

    def test_private_lists_not_loaded_wording(self):
        write(self.root, "README.md", "hello\n")
        r = self.run_gate()
        self.assertEqual(r.returncode, 0)
        self.assertIn("GREEN (0 hits) — PRIVATE LISTS NOT LOADED: this is not a release check", r.stdout)
        r = self.run_gate("--names-file", self.names)
        self.assertIn("PRIVATE PATTERNS FILE NOT LOADED", r.stdout)

    def test_summary_counts_without_matches(self):
        write(self.root, "lib/crane/a.ex", "# %s %s\n" % (NAME, TRACKER))
        write(self.root, "README.md", "%s\n" % NAME)
        r = self.run_gate("--names-file", self.names, "--summary")
        self.assertEqual(r.returncode, 1)
        self.assertNotIn(NAME, r.stdout)
        self.assertRegex(r.stdout, r"deployment-name\s+2")
        self.assertRegex(r.stdout, r"lib/\s+2")
        self.assertRegex(r.stdout, r"\(root files\)\s+1")


class GateSelfTest(unittest.TestCase):
    def test_self_test_passes_on_this_repository(self):
        r = subprocess.run([sys.executable, GATE, "--self-test"], capture_output=True, text=True, env=clean_env())
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_self_test_fails_when_a_tokenisation_path_is_blind(self):
        never = re.compile(r"(?!x)x")
        for patch in (mock.patch.object(gate, "CAMEL", never), mock.patch.object(gate, "fold", lambda s: s)):
            with self.subTest(patch=patch.attribute), patch, mock.patch("sys.stderr"):
                self.assertFalse(gate.self_test())

    def test_self_test_fails_when_a_class_is_blind(self):
        blind = [(n, re.compile(r"(?!x)x") if n == "incident-date" else rx, roots, allowed)
                 for n, rx, roots, allowed in gate.REGEX_CLASSES]
        with mock.patch.object(gate, "REGEX_CLASSES", blind), mock.patch("sys.stderr"):
            self.assertFalse(gate.self_test())


class Credentials(unittest.TestCase):
    def test_each_shape_is_caught(self):
        for shape, line in rr._planted_credentials():
            with self.subTest(shape=shape):
                self.assertIn(shape, [h[2] for h in rr.credential_hits("x", line)])

    def test_placeholders_are_not(self):
        for line in ('api_key = "example-0000000000000000"', "token: 'changeme-changeme-changeme'",
                     'secret = "<your-secret-goes-here>"', "password: 'xxxxxxxxxxxxxxxxxxxx'",
                     'api-key: "held-by-gateway-0000000"', 'token = "test-token-0123456789"',
                     "API_KEY='dummy-value-0123456789'", 'secret: "fake-secret-0123456789"',
                     'token = "gatecontrol-sentinel-value"', "a task-abcdefghijklmnopqrstuvwxyz label"):
            with self.subTest(line=line):
                self.assertEqual(rr.credential_hits("x", line), [])

    def test_self_test(self):
        with quiet():
            self.assertTrue(rr.self_test())

    def test_email_rule(self):
        self.assertEqual(len(rr.email_hits("x", "mail " + "someone" + "@" + "corp.net")), 1)
        for ok in ("noreply@example.org", "a@example.com", "1+u@users.noreply.github.com", "noreply@corp.net"):
            with self.subTest(ok=ok):
                self.assertEqual(rr.email_hits("x", ok), [])

    def test_local_only_paths(self):
        for p in ("crane.yaml", ".env", "secrets/a", "runtime/state", "a/server.key", "x.token", "k.pem",
                  "_build/x", "deps/a/b.ex", "tools/__pycache__/a.pyc", "lib/a.beam"):
            with self.subTest(p=p):
                self.assertTrue(rr.is_local_only(p))
        for p in ("lib/crane/runtime/x.ex", "config/crane.example.yaml", "config/runtime.exs", "docs/secrets.md"):
            with self.subTest(p=p):
                self.assertFalse(rr.is_local_only(p))


class ReleaseReadyTree(TempTree):
    def make_release_files(self):
        write(self.root, "LICENSE", "\n   GNU AFFERO GENERAL PUBLIC LICENSE\n  Version 3\n")
        write(self.root, "NOTICE", "elixir-crane\nCopyright (C) 2026 Ann Example <noreply@example.org>\n")
        write(self.root, "CITATION.cff", "cff-version: 1.2.0\ntitle: \"elixir-crane\"\nlicense: AGPL-3.0-only\n"
                                         "authors:\n  - family-names: Example\n    given-names: Ann\n")
        write(self.root, "mix.exs", "defmodule X do end\n")

    def test_missing_spdx_header_and_lists_are_reported(self):
        self.make_release_files()
        write(self.root, "lib/a.ex", "defmodule A do end\n")
        write(self.root, "lib/b.ex", alh.with_header("defmodule B do end\n", "hash"))
        res = {what: (ok, why) for what, ok, why in rr.checks(self.root, None, None)}
        self.assertTrue(res["LICENSE is the AGPL-3.0 text"][0])
        self.assertTrue(res["NOTICE names its copyright holder (no placeholder)"][0])
        self.assertTrue(next(v for k, v in res.items() if k.startswith("CITATION.cff"))[0])
        spdx = next(v for k, v in res.items() if k.startswith("every source file"))
        self.assertFalse(spdx[0])
        self.assertIn("1 missing", spdx[1])
        self.assertIn("lib/a.ex", spdx[1])
        self.assertNotIn("lib/b.ex", spdx[1])
        self.assertFalse(next(v for k, v in res.items() if k.startswith("the private lists were scanned"))[0])

    def test_placeholders_and_missing_files_fail(self):
        write(self.root, "NOTICE", "Copyright (C) 2026 [OWNER-NAME]\n")
        write(self.root, "CITATION.cff", "title: x\nlicense: AGPL-3.0-only\nauthors:\n- family-names: TODO\n  given-names: A\n")
        self.assertFalse(rr.check_notice(self.root)[1])
        self.assertFalse(rr.check_citation(self.root)[1])
        self.assertFalse(rr.check_license(self.root)[1])

    def test_credential_binary_and_mail_reported_in_tree(self):
        self.make_release_files()
        write(self.root, "config/a.exs", rr._planted_credentials()[2][1] + "\n")
        write(self.root, "priv/blob.bin", b"\x00\xff")
        write(self.root, "docs/a.md", "ask " + "someone" + "@" + "corp.net\n")
        res = {what: ok for what, ok, _ in rr.checks(self.root, None, None)}
        self.assertFalse(res["no credential-shaped string in tracked text"])
        self.assertFalse(res["no binary or over-1MB file outside ALLOWED_BINARY"])
        self.assertFalse(res["no e-mail address other than noreply@ / example domains"])


def quiet_main(argv):
    with quiet():
        return alh.main(argv)


class LicenseHeaders(TempTree):
    def test_idempotent_and_preserves_shebang(self):
        script = write(self.root, "tools/run.py", "#!/usr/bin/env python3\nprint(1)\n")
        enc = write(self.root, "priv/enc.py", "# -*- coding: utf-8 -*-\nx = 1\n")
        ex = write(self.root, "lib/a.ex", "defmodule A do end\n")
        c = write(self.root, "c_src/a.c", "int x;\n")
        write(self.root, "test/gate_fixtures/skip.ex", "nothing\n")
        self.assertEqual(quiet_main(["--root", self.root, "--check"]), 1)
        quiet_main(["--root", self.root])
        first = {p: read(p) for p in (script, enc, ex, c)}
        quiet_main(["--root", self.root])
        self.assertEqual(first, {p: read(p) for p in first})
        self.assertEqual(quiet_main(["--root", self.root, "--check"]), 0)
        lines = first[script].split("\n")
        self.assertEqual(lines[0], "#!/usr/bin/env python3")
        self.assertEqual(lines[1], "# SPDX-License-Identifier: AGPL-3.0-only")
        self.assertTrue(lines[2].startswith("# Copyright (C) 2026 the elixir-crane authors."))
        self.assertEqual(lines[3:], ["", "print(1)", ""])
        self.assertTrue(first[enc].startswith("# -*- coding: utf-8 -*-\n# SPDX"))
        self.assertTrue(first[c].startswith("/* SPDX-License-Identifier: AGPL-3.0-only */\n/* Copyright"))
        self.assertTrue(first[ex].endswith("\n\ndefmodule A do end\n"))
        self.assertEqual(read(os.path.join(self.root, "test/gate_fixtures/skip.ex")), "nothing\n")

    def test_other_licence_left_alone(self):
        text = "# SPDX-License-Identifier: MIT\nx = 1\n"
        self.assertEqual(alh.with_header(text, "hash"), text)
        self.assertEqual(alh.header_state(text), "other")

if __name__ == "__main__":
    unittest.main()
