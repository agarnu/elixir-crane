#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Is this tree ready to be published? Every release blocker that a command can check, in one place.

  python3 tools/release_ready.py --names-file N --patterns-file P
  CRANE_RELEASE_NAMES=N CRANE_RELEASE_PATTERNS=P python3 tools/release_ready.py
  python3 tools/release_ready.py --self-test     # the credential scan's own positive control

Exit 0 only when every checkable item passes. It never declares the tree ready on its own:
the items it cannot check are printed every time as MANUAL. Without both private lists the
private scan has not run, and that counts as a failure, not as a pass.

The history of the development repository is not checked here because it is never
published: the public tree is cut from it as one fresh commit, by a tool that stays in the
development repository (tools/make_public_history.py there; absent from a published tree).
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
TOOLS = os.path.join(REPO, "tools")
sys.path.insert(0, TOOLS)
# No __pycache__ next to the sibling tools: it is not ignored, and this check would then
# flag bytecode it wrote itself as a local-only file.
sys.dont_write_bytecode = True
import add_license_headers  # noqa: E402  (sibling tool: the same file list and header predicate)
import literal_gate  # noqa: E402  (sibling tool: the same copyright-line parser)

GATE = os.path.join(TOOLS, "literal_gate.py")
PLACEHOLDER_MARKS = ("[", "<name>", "TODO")
MAX_BYTES = 1_000_000

# Paths allowed to be binary or over MAX_BYTES. Each entry is a deliberate decision.
ALLOWED_BINARY: tuple[str, ...] = ()
# Paths allowed to contain credential-shaped strings (a test that must plant a real-looking
# shape). Prefer placeholder values the rule below accepts; list a path here only if not.
# a test that plants a key-shaped sentinel and proves it never leaks into output
ALLOWED_CREDENTIAL_FIXTURES: tuple[str, ...] = ("tools/crane_cli/tests/test_providers.py",)

# Credential shapes. The left boundaries keep `task-…` or `disk-…` from reading as `sk-…`.
CREDENTIAL_SHAPES = (
    ("private-key", re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----")),
    ("sk-key", re.compile(r"(?<![A-Za-z0-9])sk-[A-Za-z0-9_-]{20,}")),
    ("github-token", re.compile(r"(?<![A-Za-z0-9])ghp_[A-Za-z0-9]{30,}")),
    ("hf-token", re.compile(r"(?<![A-Za-z0-9])hf_[A-Za-z0-9]{30,}")),
    ("slack-token", re.compile(r"(?<![A-Za-z0-9])xox[baprs]-[A-Za-z0-9-]{10,}")),
    ("aws-access-key", re.compile(r"(?<![A-Za-z0-9])AKIA[0-9A-Z]{16}")),
    ("bot-token", re.compile(r"\b\d{8,10}:[A-Za-z0-9_-]{30,}\b")),
)
ASSIGNED_SECRET = re.compile(r"""(api[_-]?key|token|secret|password)\s*[:=]\s*["']([^"'\s]{16,})["']""", re.I)
PLACEHOLDER_VALUE = ("example", "changeme", "<", "xxx", "held-by-gateway", "test", "dummy", "fake", "sentinel")

EMAIL = re.compile(r"(?<![\w.%+-])([A-Za-z0-9._%+-]+)@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*\.[A-Za-z]{2,})\b")
EMAIL_OK_DOMAINS = ("example.com", "example.org")

LOCAL_ONLY_SUFFIXES = (".key", ".token", ".pem", ".beam", ".pyc")
LOCAL_ONLY_DIRS = ("_build", "deps", "__pycache__")
LOCAL_ONLY_ROOT_DIRS = ("secrets", "runtime")   # lib/crane/runtime/ is shipped code

MANUAL = [
    "the model-assisted full read of every shipped file was done and its report is recorded",
    "the clean-room install from the README was run",
    "every licence in THIRD-PARTY-NOTICES.md was re-read at its source",
    "the owner's public identity is configured in local git config (release.name, release.email)",
    "the development repository's history is never published: the public tree is cut from it "
    "as ONE commit (tools/make_public_history.py, kept in the development repository)",
]


# --- the file list ---------------------------------------------------------------------

def tree_files(root: str) -> list[str]:
    """What would ship: tracked plus untracked-but-not-ignored files in a git work tree
    (a `git add -A` away from being committed), else every file under root."""
    top = subprocess.run(["git", "-C", root, "rev-parse", "--show-toplevel"], capture_output=True, text=True)
    if top.returncode == 0 and os.path.realpath(top.stdout.strip()) == os.path.realpath(root):
        r = subprocess.run(["git", "-C", root, "ls-files", "-z", "--cached", "--others", "--exclude-standard"],
                           capture_output=True, text=True, check=True)
        return sorted(set(p for p in r.stdout.split("\0") if p))
    out = []
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [d for d in dirnames if d != ".git"]
        rel_dir = os.path.relpath(dirpath, root).replace(os.sep, "/")
        for fn in filenames:
            out.append(fn if rel_dir == "." else rel_dir + "/" + fn)
    return sorted(out)


def is_local_only(rel: str) -> bool:
    parts = rel.split("/")
    base = parts[-1]
    return (base in ("crane.yaml", ".env") or base.endswith(LOCAL_ONLY_SUFFIXES)
            or parts[0] in LOCAL_ONLY_ROOT_DIRS and len(parts) > 1
            or any(p in LOCAL_ONLY_DIRS for p in parts[:-1]))


def read_text(root: str, rel: str):
    """(text or None, size). None: missing, or not UTF-8 text."""
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        return None, 0
    with open(path, "rb") as fh:
        data = fh.read()
    if b"\x00" in data[:8192]:
        return None, len(data)
    try:
        return data.decode("utf-8"), len(data)
    except UnicodeDecodeError:
        return None, len(data)


# --- the content scans (also used by the self-test) ------------------------------------

def credential_hits(rel: str, text: str) -> list[tuple[str, int, str]]:
    """(path, line, shape) for every credential-shaped string. The value is never echoed."""
    if rel in ALLOWED_CREDENTIAL_FIXTURES:
        return []
    out = []
    for i, line in enumerate(text.split("\n"), 1):
        for shape, rx in CREDENTIAL_SHAPES:
            if rx.search(line):
                out.append((rel, i, shape))
        for m in ASSIGNED_SECRET.finditer(line):
            if not any(p in m.group(2).lower() for p in PLACEHOLDER_VALUE):
                out.append((rel, i, "assigned-secret"))
    return out


def email_hits(rel: str, text: str) -> list[tuple[str, int, str]]:
    out = []
    for i, line in enumerate(text.split("\n"), 1):
        for m in EMAIL.finditer(line):
            local, domain = m.group(1).lower(), m.group(2).lower()
            if local in ("noreply", "no-reply") or domain.endswith("noreply.github.com"):
                continue
            if any(domain == d or domain.endswith("." + d) for d in EMAIL_OK_DOMAINS):
                continue
            out.append((rel, i, m.group(0)))
    return out


def _first(items, n=5):
    return "; ".join(items[:n]) + (" …" if len(items) > n else "")


# --- the checks ------------------------------------------------------------------------

def check_license(root):
    path = os.path.join(root, "LICENSE")
    if not os.path.isfile(path):
        return ("LICENSE is the AGPL-3.0 text", False, "LICENSE is missing")
    with open(path, encoding="utf-8", errors="replace") as fh:
        first = next((l for l in fh if l.strip()), "")
    return ("LICENSE is the AGPL-3.0 text", "GNU AFFERO GENERAL PUBLIC LICENSE" in first,
            "the first non-blank line is %r" % first.strip()[:80])


def check_notice(root):
    what = "NOTICE names its copyright holder (no placeholder)"
    path = os.path.join(root, "NOTICE")
    if not os.path.isfile(path):
        return (what, False, "NOTICE is missing")
    with open(path, encoding="utf-8", errors="replace") as fh:
        m = literal_gate.HOLDER_LINE.search(fh.read())
    if not m:
        return (what, False, "no `Copyright (C) YEAR NAME` line in NOTICE")
    bad = [p for p in PLACEHOLDER_MARKS if p in m.group(1)]
    return (what, not bad and bool(literal_gate.holder_name(root)), "the copyright line has a placeholder: %s" % bad)


def parse_cff(text: str):
    """The top-level `key: value` pairs and the `authors:` list of a CITATION.cff, enough
    to check it; not a YAML parser."""
    def unq(v):
        v = v.strip()
        return v[1:-1] if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'" else v
    top, authors, cur, in_authors = {}, [], None, False
    for line in text.splitlines():
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        item = line.lstrip().startswith("-")
        if not line[0].isspace() and not (in_authors and item):
            key, _, val = line.partition(":")
            top[key.strip()] = unq(val)
            in_authors = key.strip() == "authors"
            continue
        if in_authors:
            s = line.strip()
            if item:
                cur = {}
                authors.append(cur)
                s = s[1:].strip()
            if cur is not None and ":" in s:
                key, _, val = s.partition(":")
                cur[key.strip()] = unq(val)
    return top, authors


def check_citation(root):
    what = "CITATION.cff: AGPL-3.0-only, a title, an author with family and given names, no placeholder"
    path = os.path.join(root, "CITATION.cff")
    if not os.path.isfile(path):
        return (what, False, "CITATION.cff is missing")
    with open(path, encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    top, authors = parse_cff(text)
    problems = []
    if top.get("license") != "AGPL-3.0-only":
        problems.append("license is %r" % top.get("license"))
    if not top.get("title"):
        problems.append("no title")
    named = [a for a in authors if a.get("family-names") and a.get("given-names")]
    if not named:
        problems.append("no author with both family-names and given-names")
    fields = [top.get("title", "")] + [v for a in authors for v in a.values()]
    if "TODO" in text or "<name>" in text or any("[" in f or "<" in f for f in fields):
        problems.append("a placeholder is left")
    return (what, not problems, "; ".join(problems))


def unpublished(root):
    """Files a development checkout carries that are never published. The list lives with the
    tool that makes the public tree; in a published tree that tool is absent and so is the list."""
    path = os.path.join(root, "tools", "make_public_history.py")
    if not os.path.exists(path):
        return ()
    with open(path, encoding="utf-8") as fh:
        m = re.search(r"^DEV_ONLY\s*=\s*\((.*?)^\)", fh.read(), re.S | re.M)
    return tuple(re.findall(r'"([^"]+)"', m.group(1))) if m else ()


def check_gate(root, names_file, patterns_file):
    out = []
    r = subprocess.run([sys.executable, GATE, "--self-test"], capture_output=True, text=True)
    out.append(("the literal gate can still see (self-test RED on its control)", r.returncode == 0,
                (r.stdout + r.stderr).strip()[-400:]))
    args = [sys.executable, GATE, "--root", root, "--json"]
    for rel in unpublished(root):
        args += ["--exclude", rel]
    if names_file:
        args += ["--names-file", names_file]
    if patterns_file:
        args += ["--patterns-file", patterns_file]
    r = subprocess.run(args, capture_output=True, text=True)
    try:
        res = json.loads(r.stdout)
        # counts and locations only: the matched words may be the private ones
        why = "%d hit(s) %s, e.g. %s" % (len(res["hits"]), json.dumps(res["summary"]["by_class"]),
                                         _first(["%s:%d" % (h["path"], h["line"]) for h in res["hits"]], 3))
    except (ValueError, KeyError):
        why = "the gate is broken: " + (r.stdout + r.stderr).strip()[-300:]
    out.append(("the literal gate is green with both private lists", r.returncode == 0 and bool(names_file and patterns_file), why))
    lists_ok = all(f and os.path.isfile(f) for f in (names_file, patterns_file))
    out.append(("the private lists were scanned (names and patterns files given and readable)", lists_ok,
                "pass --names-file and --patterns-file, or set CRANE_RELEASE_NAMES and CRANE_RELEASE_PATTERNS"))
    return out


def checks(root, names_file, patterns_file):
    out = [check_license(root), check_notice(root), check_citation(root),
           ("mix.exs exists", os.path.isfile(os.path.join(root, "mix.exs")), "mix.exs is missing")]
    out += check_gate(root, names_file, patterns_file)

    missing, other = add_license_headers.check(root)
    out.append(("every source file starts with SPDX-License-Identifier: AGPL-3.0-only",
                not missing and not other,
                "%d missing, %d with another licence; first: %s (fix: tools/add_license_headers.py)"
                % (len(missing), len(other), _first(missing + other))))

    files = tree_files(root)
    local = [f for f in files if is_local_only(f)]
    out.append(("nothing that must stay local is tracked (crane.yaml, secrets/, runtime/, keys, .env, builds)",
                not local, "%d path(s): %s" % (len(local), _first(local))))

    creds, mails, binary = [], [], []
    for rel in files:
        if is_local_only(rel):
            continue
        text, size = read_text(root, rel)
        if (text is None and size) or size > MAX_BYTES:
            if rel not in ALLOWED_BINARY:
                binary.append("%s (%s)" % (rel, "%d bytes" % size if size > MAX_BYTES else "not UTF-8"))
        if text is None:
            continue
        creds += credential_hits(rel, text)
        mails += email_hits(rel, text)
    out.append(("no credential-shaped string in tracked text", not creds,
                "%d: %s" % (len(creds), _first(["%s:%d %s" % c for c in creds]))))
    out.append(("no binary or over-1MB file outside ALLOWED_BINARY", not binary,
                "%d: %s" % (len(binary), _first(binary))))
    out.append(("no e-mail address other than noreply@ / example domains", not mails,
                "%d: %s" % (len(mails), _first(["%s:%d" % m[:2] for m in mails]))))
    return out


# --- self-test -------------------------------------------------------------------------

def _planted_credentials():
    """One line per credential shape, assembled from parts so this file never contains
    the shape itself (and so stays clean under its own scan)."""
    a = "A1b2C3d4E5f6G7h8J9k0L1m2N3p4Q5r6S7"
    return [
        ("private-key", "-----" + "BEGIN RSA " + "PRIVATE KEY-----"),
        ("sk-key", "key = s" + "k-" + a),
        ("github-token", "g" + "hp_" + a),
        ("hf-token", "h" + "f_" + a),
        ("slack-token", "x" + "oxb-" + "1234567890-abcdef"),
        ("aws-access-key", "AK" + "IA" + "Q2W3E4R5T6Y7U8I9"),
        ("bot-token", "1234567" + "89:" + a),
        ("assigned-secret", "pass" + "word = '" + "Zq8vR2mN4kL7pX1wQ3" + "'"),
    ]


def self_test() -> bool:
    tmp = tempfile.mkdtemp(prefix="release-ready-")
    try:
        planted = _planted_credentials()
        lines = [p[1] for p in planted]
        clean = ["api_key = \"example-0000000000000000\"", "token: 'held-by-gateway-000000000'",
                 "a task-abcdefghijklmnopqrstuvwxyz label", "mail noreply@example.org"]
        mail = "maintainer" + "@" + "mailhost.net"
        with open(os.path.join(tmp, "planted.txt"), "w", encoding="utf-8") as fh:
            fh.write("\n".join(lines + clean + [mail]) + "\n")
        with open(os.path.join(tmp, "planted.txt"), encoding="utf-8") as fh:
            text = fh.read()
        found = {(line, shape) for _, line, shape in credential_hits("planted.txt", text)}
        ok = True
        for i, (shape, _) in enumerate(planted, 1):
            if (i, shape) not in found:
                print("self-test: the %s shape on line %d was NOT reported" % (shape, i), file=sys.stderr)
                ok = False
        stray = [f for f in found if f[0] > len(planted)]
        if stray:
            print("self-test: a placeholder or harmless line was reported: %s" % stray, file=sys.stderr)
            ok = False
        mails = email_hits("planted.txt", text)
        if [m[1] for m in mails] != [len(lines) + len(clean) + 1]:
            print("self-test: e-mail scan expected exactly the planted address, got lines %s"
                  % [m[1] for m in mails], file=sys.stderr)
            ok = False
        if ok:
            print("self-test: every planted credential shape (%d) and the planted address were reported; "
                  "placeholders were not" % len(planted))
        return ok
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--names-file", default=os.environ.get("CRANE_RELEASE_NAMES"))
    ap.add_argument("--patterns-file", default=os.environ.get("CRANE_RELEASE_PATTERNS"))
    ap.add_argument("--root", default=REPO, help="tree to check (default: this repository)")
    ap.add_argument("--self-test", action="store_true", help="plant one of each credential shape, require each reported")
    a = ap.parse_args(argv)
    if a.self_test:
        return 0 if self_test() else 2

    results = checks(os.path.abspath(a.root), a.names_file, a.patterns_file)
    for what, ok, why in results:
        print("%s  %s%s" % ("PASS" if ok else "FAIL", what, "" if ok else "\n      " + why))
    for m in MANUAL:
        print("MANUAL  " + m)
    failed = sum(1 for _, ok, _ in results if not ok)
    print("release-ready: %s (%d of %d checkable items fail; %d manual items)" % (
        "NO" if failed else "checkable items pass", failed, len(results), len(MANUAL)))
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
