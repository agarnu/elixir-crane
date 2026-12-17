#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Deployment-literal gate.

The portability rule of this repository: no person, persona, host path, tracker number, incident
date, development-session label or model id anywhere in the shipped tree. This gate is the
mechanical half of that rule. It is deliberately dumb: a few regex classes, a hashed word
list, optional private regex patterns, a list of roots, and a short list of places where a
class is allowed because that place legitimately needs it.

Why the names are hashed, and why the shipped list holds only the sentinel: a public
denylist that spells out the prototype's people and side-systems would itself be the leak
the rule exists to prevent, and a short word is recoverable from its hash by trying a
dictionary. So tools/literal_gate_names.sha256 ships ONE hash, the self-test sentinel; the
real words live in a plaintext file outside the repository (--names-file, or the
environment variable CRANE_RELEASE_NAMES), and private regexes in a second file
(--patterns-file, or CRANE_RELEASE_PATTERNS), one `class<TAB>regex` per line. The release
check (tools/release_ready.py) requires both.

Names are matched as whole lowercase word tokens [a-z][a-z0-9]*. `_` and `-` are not word
characters, so snake_case and kebab-case already split; CamelCase is split as well, and
every line is also tokenised after an NFKD accent fold, so an accented spelling trips too.

Exit status: 0 = green (no hits), 1 = red (hits printed as path:line: class 'match'),
2 = the gate itself is broken (self-test did not see its control, or an input file is
malformed).

Usage:
  python3 tools/literal_gate.py                     # public classes only (what CI runs)
  python3 tools/literal_gate.py --self-test         # plant the positive control, require RED
  python3 tools/literal_gate.py --names-file N --patterns-file P   # the release check
  python3 tools/literal_gate.py --summary           # counts per class and directory
  python3 tools/literal_gate.py --json              # machine-readable result

A green scan without a red self-test is meaningless: the control proves the gate can
still see.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
import unicodedata

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
SELF = "tools/literal_gate.py"
NAMES_FILE = "tools/literal_gate_names.sha256"
CONTROL = os.path.join("test", "gate_fixtures", "positive_control.ex.txt")
# sha256[:16] of the sentinel word. The word itself lives only in the positive-control
# fixture (a skipped directory), so neither this file nor the hash list has to spell it.
SENTINEL_HASH = "81dcedb58adf7618"

# Directories never scanned. The fixture directories hold planted controls and must stay
# out of the normal scan, otherwise the tree is red by construction. Entries with a `/`
# match by path from the root. The rest match by directory name anywhere, except
# ROOT_ONLY: `secrets/` and `runtime/` are a user's local state at the root, while
# lib/crane/runtime/ is shipped code that must be scanned.
SKIP_DIRS = {".git", "_build", "deps", "node_modules", "test/gate_fixtures",
             "tools/tests/gate_fixtures", "secrets", "runtime", "__pycache__"}
ROOT_ONLY = {"secrets", "runtime"}
# A user's local config at the root; it is gitignored and never ships.
SKIP_ROOT_FILES = {"crane.yaml"}

# Files known to be text. Any other file is scanned as well when it decodes as UTF-8 and
# has no NUL byte in its first 8 KB, so a new extension cannot hide text; a file that does
# not decode is reported as unscanned-binary, never silently skipped.
TEXT_EXT = {".ex", ".exs", ".eex", ".heex", ".md", ".yml", ".yaml", ".json", ".toml",
            ".sh", ".py", ".txt", ".cfg", ".conf", ".env", ".example", ".container",
            ".service", ".socket", ".volume", ".network", ".sha256",
            ".c", ".h", ".cff", ".lock", ".ignore", ".containerignore", ".dockerignore"}
TEXT_NAMES = {"Makefile", "crane", "NOTICE", "LICENSE"}
SNIFF_BYTES = 8192

WORD = re.compile(r"[a-z][a-z0-9]*")
# Zero-width split points of CamelCase: `fooBar` -> `foo Bar`, `HTTPServer` -> `HTTP Server`.
CAMEL = re.compile(r"(?<=[a-z0-9])(?=[A-Z])|(?<=[A-Z])(?=[A-Z][a-z])")

# Dates that are data by design and exempt everywhere: two protocol-version values sent on
# the wire, and the release date carried by document front matter.
DATE_LITERAL_EXEMPT = {"2023-06-01", "2025-11-25", "2026-12-11"}

# A regex class = (name, compiled regex, roots it applies to or None for all, allowed
# path prefixes). Allowed prefixes are the places where the class is permitted.
REGEX_CLASSES = [
    # Host paths of ANY developer machine. Never valid in a shipped tree.
    ("host-path",
     re.compile(r"(/run/media/|/workspaces?/|/home/[a-z0-9_-]+/|/basedir\b)"),
     None, (SELF,)),
    # Tracker numbers, in code and docs alike: rationale is written as a generalised
    # paragraph, never as "fixed in number N". Quoted forms count too.
    ("tracker-number",
     re.compile(r"(?<![\w&])#\d{3,5}\b"),
     None, ()),
    # Incident dates. Only the changelog, the citation, the CLI's dated data, the provider
    # document (which quotes provider API versions) and the test of the budget week's
    # calendar arithmetic may carry dates.
    ("incident-date",
     # bounded on digits, not on word characters, so the date inside a timestamp trips too
     re.compile(r"(?<!\d)20[2-9]\d-[01]\d-[0-3]\d(?!\d)"),
     None, ("CHANGELOG.md", "CITATION.cff", "tools/crane_cli/data/", "docs/PROVIDERS.md",
            "test/crane/cost_ledger_week_test.exs")),
    # Labels of the development sessions that wrote or measured something: a
    # word-and-hyphen name ending in a day as MMDD or DDMM. A plain range of numbers
    # (`300-1200`) is not one; a fixture directory named with an underscore is a path.
    ("session-label",
     re.compile(r"(?<![\w/.-])(?=[0-9]*[a-z])[a-z0-9]+(?:-[a-z0-9]+)*-(?:1[0-2][0-3]\d|[0-3]\d1[0-2])(?![\w-])", re.I),
     None, (SELF,)),
    # Model ids. The runtime chooses models by ROLE from what an install has; a literal
    # model id belongs in the CLI, the docs, the example config and deploy files (not
    # roots here), and in the embedding server, whose model is a real dependency.
    # Families named by a trailing hyphen (`gemini-2.5`, `mistral-large`) need the
    # opposite guard: the id continues, so a letter or digit MUST follow.
    ("model-id",
     re.compile(r"(?<![a-z0-9_])(?:(?:claude-(?:[a-z]+-)?\d|gpt-\d|gemma\d*|qwen\d*|llama-?\d|nomic-embed"
                r"|glm-\d|deepseek|kimi)(?![a-z0-9])|(?:mistral|gemini|grok)-(?=[a-z0-9]))", re.I),
     ("lib/", "priv/", "config/config.exs", "config/runtime.exs", "rel/", "c_src/"),
     ("lib/crane/embedding_server.ex",)),
]
NAME_CLASS = "deployment-name"
BUILTIN_CLASSES = {NAME_CLASS} | {c[0] for c in REGEX_CLASSES}

# The files whose whole point is to name the copyright holder: there, and only there, the
# holder's own name is attribution, not a leak.
ATTRIBUTION_FILES = ("LICENSE", "NOTICE", "CITATION.cff")
# `Copyright (C) 2026 Name`, `(c)`, year ranges; a trailing `<mail or url>` or `, more`
# is not part of the name.
HOLDER_LINE = re.compile(r"^\s*Copyright\s+\([cC]\)\s+\d{4}(?:\s*[-,]\s*\d{4})*,?\s+(.+?)\s*$", re.M)


class GateError(Exception):
    """The gate cannot give a trustworthy answer (exit 2)."""


def hash_word(word: str) -> str:
    return hashlib.sha256(word.encode()).hexdigest()[:16]


def fold(text: str) -> str:
    """NFKD accent fold to ASCII: combining marks dropped, other non-ASCII becomes a space."""
    out = []
    for ch in unicodedata.normalize("NFKD", text):
        if ord(ch) < 128:
            out.append(ch)
        elif not unicodedata.combining(ch):
            out.append(" ")
    return "".join(out)


def tokens(line: str) -> list[str]:
    """Every lowercase word token of a line: plain, CamelCase-split, and both again after an
    accent fold. Order of first appearance, no duplicates."""
    seen: dict[str, None] = {}
    for variant in (line, fold(line)):
        for form in (variant, CAMEL.sub(" ", variant)):
            for tok in WORD.findall(form.lower()):
                seen.setdefault(tok, None)
    return list(seen)


def load_hashes(names_file: str | None, shipped: bool = True) -> set[str]:
    """The shipped hash list (sentinel only) plus the hash of every word of a private names
    file. A names-file entry that could never be a token is an error, not a silent no-op."""
    hashes: set[str] = set()
    path = os.path.join(REPO, NAMES_FILE)
    if shipped and os.path.exists(path):
        with open(path, encoding="utf-8") as fh:
            for line in fh:
                line = line.strip()
                if line and not line.startswith("#"):
                    hashes.add(line)
    if names_file:
        try:
            fh = open(names_file, encoding="utf-8")
        except OSError as e:
            raise GateError("cannot read the names file: %s" % e.strerror)
        with fh:
            for n, line in enumerate(fh, 1):
                w = line.strip().lower()
                if not w or w.startswith("#"):
                    continue
                folded = fold(w)
                if not WORD.fullmatch(folded):
                    raise GateError("names file line %d is not a single word [a-z][a-z0-9]* "
                                    "and could never match" % n)
                hashes.add(hash_word(w))
                hashes.add(hash_word(folded))
    return hashes


def load_patterns(patterns_file: str | None) -> list[tuple[str, re.Pattern]]:
    """`class<TAB>regex` lines, compiled case-insensitive. A malformed line is an error: a
    pattern that is silently skipped is a check that silently stopped running. Messages give
    the line number only, never the private regex."""
    if not patterns_file:
        return []
    try:
        fh = open(patterns_file, encoding="utf-8")
    except OSError as e:
        raise GateError("cannot read the patterns file: %s" % e.strerror)
    out = []
    with fh:
        for n, raw in enumerate(fh, 1):
            line = raw.rstrip("\r\n")
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            where = "patterns file line %d" % n
            if "\t" not in line:
                raise GateError(where + ": expected class<TAB>regex")
            cname, rx = line.split("\t", 1)
            cname = cname.strip()
            if not re.fullmatch(r"[a-z0-9][a-z0-9-]*", cname):
                raise GateError(where + ": class must be lowercase letters, digits and hyphens")
            if cname in BUILTIN_CLASSES:
                raise GateError(where + ": class %r is a built-in class" % cname)
            if not rx:
                raise GateError(where + ": empty regex")
            try:
                compiled = re.compile(rx, re.I)
            except re.error as e:
                raise GateError(where + ": regex does not compile (%s)" % e.msg)
            if compiled.search(""):
                raise GateError(where + ": regex matches the empty string, so it would hit every line")
            out.append((cname, compiled))
    return out


def holder_name(root: str) -> str | None:
    """The copyright holder on the first `Copyright (C) YEAR NAME` line of NOTICE if it
    exists, else LICENSE."""
    for fname in ("NOTICE", "LICENSE"):
        path = os.path.join(root, fname)
        if not os.path.exists(path):
            continue
        with open(path, "r", encoding="utf-8", errors="replace") as fh:
            m = HOLDER_LINE.search(fh.read())
        if not m:
            return None
        name = re.split(r"\s*[<,]", m.group(1), maxsplit=1)[0].strip().rstrip(".").strip()
        return name or None
    return None


def holder_words(root: str) -> set[str]:
    name = holder_name(root)
    return set(tokens(name)) if name else set()


def _skip_dir(rel: str, name: str) -> bool:
    if rel in SKIP_DIRS:
        return True
    return name in SKIP_DIRS and name not in ROOT_ONLY and "/" not in name


def iter_files(root: str):
    """Every file under root that is not in a skipped directory, as a `/` relative path."""
    for dirpath, dirnames, filenames in os.walk(root):
        rel_dir = os.path.relpath(dirpath, root).replace(os.sep, "/")
        rel_dir = "" if rel_dir == "." else rel_dir
        dirnames[:] = sorted(d for d in dirnames
                             if not _skip_dir(rel_dir + "/" + d if rel_dir else d, d))
        for fn in sorted(filenames):
            if fn == ".git":  # a worktree's `gitdir:` pointer file; not part of the tree
                continue
            if not rel_dir and fn in SKIP_ROOT_FILES:
                continue
            yield rel_dir + "/" + fn if rel_dir else fn


def read_text(path: str, rel: str) -> str | None:
    """The file's text, or None when it is not text (undecodable, or NUL in a file whose
    name does not say text)."""
    try:
        with open(path, "rb") as fh:
            data = fh.read()
    except OSError:
        return None
    base = rel.rsplit("/", 1)[-1]
    known = os.path.splitext(base)[1] in TEXT_EXT or base in TEXT_NAMES
    if not known and b"\x00" in data[:SNIFF_BYTES]:
        return None
    try:
        return data.decode("utf-8")
    except UnicodeDecodeError:
        return None


def scan(root: str, hashes: set[str], patterns=(), exclude=()) -> tuple[list[dict], list[str]]:
    """(hits, unscanned binary paths) for the tree at root. `exclude` names files or directory
    prefixes that are not part of what gets published and are left out of the scan."""
    hits: list[dict] = []
    binary: list[str] = []
    holder = holder_words(root)
    for rel in iter_files(root):
        if any(rel == e or rel.startswith(e.rstrip("/") + "/") for e in exclude):
            continue
        text = read_text(os.path.join(root, rel), rel)
        if text is None:
            binary.append(rel)
            continue
        exempt_holder = rel in ATTRIBUTION_FILES or (
            rel.startswith("research/") and rel.endswith(".md")
        )
        for i, line in enumerate(text.split("\n"), 1):
            if rel != NAMES_FILE:
                for tok in tokens(line):
                    if exempt_holder and tok in holder:
                        continue
                    if hash_word(tok) in hashes:
                        hits.append({"path": rel, "line": i, "class": NAME_CLASS, "match": tok})
            for cname, rx, roots, allowed in REGEX_CLASSES:
                if roots and not any(rel.startswith(r) for r in roots):
                    continue
                if any(rel.startswith(a) for a in allowed):
                    continue
                for m in rx.finditer(line):
                    if cname == "incident-date" and m.group(0) in DATE_LITERAL_EXEMPT:
                        continue
                    hits.append({"path": rel, "line": i, "class": cname, "match": m.group(0)})
            for cname, rx in patterns:
                for m in rx.finditer(line):
                    hits.append({"path": rel, "line": i, "class": cname, "match": m.group(0)})
    return hits, binary


def summarize(hits: list[dict]) -> dict:
    by_class: dict[str, int] = {}
    by_dir: dict[str, int] = {}
    for h in hits:
        by_class[h["class"]] = by_class.get(h["class"], 0) + 1
        top = h["path"].split("/", 1)[0] + "/" if "/" in h["path"] else "(root files)"
        by_dir[top] = by_dir.get(top, 0) + 1
    return {"by_class": dict(sorted(by_class.items())), "by_directory": dict(sorted(by_dir.items()))}


def lists_note(names_file, patterns_file) -> str:
    if not names_file and not patterns_file:
        return " — PRIVATE LISTS NOT LOADED: this is not a release check"
    if not names_file:
        return " — PRIVATE NAMES FILE NOT LOADED: this is not a release check"
    if not patterns_file:
        return " — PRIVATE PATTERNS FILE NOT LOADED: this is not a release check"
    return ""


# --- self-test -------------------------------------------------------------------------

CONTROL_PATTERN = ("control-pattern", r"gatepatterncontrol\d+")
# Each line of the control carrying `form=<kind>` must produce a deployment-name hit on
# that very line; together they prove every tokenisation path on its own.
REQUIRED_FORMS = {"plain", "snake", "kebab", "upper-snake", "camel", "accent"}
FORM_MARK = re.compile(r"form=([a-z-]+)")


def _fail(msg: str) -> bool:
    print("self-test: " + msg, file=sys.stderr)
    return False


def self_test() -> bool:
    """Plant the positive control into a throwaway tree shaped like this repository and
    require RED on every class, on every tokenisation form, on a private pattern, the
    holder exemption in NOTICE only, and the unscanned-binary report."""
    control = os.path.join(REPO, CONTROL)
    if not os.path.exists(control):
        return _fail("positive control missing at " + CONTROL)
    shipped = load_hashes(None)
    if SENTINEL_HASH not in shipped:
        return _fail("the sentinel hash is missing from " + NAMES_FILE)
    with open(control, encoding="utf-8") as fh:
        control_text = fh.read()
    sentinel = next((t for t in WORD.findall(control_text.lower()) if hash_word(t) == SENTINEL_HASH), None)
    if sentinel is None:
        return _fail("the positive control does not contain the sentinel word")
    forms = {}
    for i, line in enumerate(control_text.split("\n"), 1):
        m = FORM_MARK.search(line)
        if m:
            forms[i] = m.group(1)
    if set(forms.values()) != REQUIRED_FORMS:
        return _fail("the control must mark exactly the forms %s, it marks %s"
                     % (sorted(REQUIRED_FORMS), sorted(set(forms.values()))))

    lists = tempfile.mkdtemp(prefix="literal-gate-lists-")
    tmp = tempfile.mkdtemp(prefix="literal-gate-")
    try:
        names_path = os.path.join(lists, "names.txt")
        patterns_path = os.path.join(lists, "patterns.txt")
        with open(names_path, "w", encoding="utf-8") as fh:
            fh.write("# self-test names file: the sentinel only\n%s\n" % sentinel)
        with open(patterns_path, "w", encoding="utf-8") as fh:
            fh.write("# self-test patterns file\n%s\t%s\n" % CONTROL_PATTERN)
        from_file = load_hashes(names_path, shipped=False)
        if SENTINEL_HASH not in from_file:
            return _fail("a names file holding the sentinel word does not hash to the sentinel")
        patterns = load_patterns(patterns_path)

        os.makedirs(os.path.join(tmp, "lib", "crane"))
        os.makedirs(os.path.join(tmp, "docs"))
        os.makedirs(os.path.join(tmp, "priv"))
        shutil.copy(control, os.path.join(tmp, "lib", "crane", "planted.ex"))
        # docs/ is outside the model-id roots but inside every other class's reach.
        shutil.copy(control, os.path.join(tmp, "docs", "planted.md"))
        with open(os.path.join(tmp, "NOTICE"), "w", encoding="utf-8") as fh:
            fh.write("elixir-crane\nCopyright (C) 2026 %s Holder <noreply@example.org>\n" % sentinel.capitalize())
        with open(os.path.join(tmp, "lib", "crane", "holder.ex"), "w", encoding="utf-8") as fh:
            fh.write("# maintained by %s Holder\n" % sentinel.capitalize())
        with open(os.path.join(tmp, "priv", "planted.bin"), "wb") as fh:
            fh.write(b"\x89\xff\xfe\x00\x01 not text \xc3\x28")

        hits, binary = scan(tmp, from_file | shipped, patterns)
        ok = True
        missing = (BUILTIN_CLASSES | {CONTROL_PATTERN[0]}) - {h["class"] for h in hits}
        if missing:
            ok = _fail("control did NOT trip these classes: %s" % sorted(missing))
        name_lines = {h["line"] for h in hits if h["path"] == "lib/crane/planted.ex" and h["class"] == NAME_CLASS}
        for line_no, form in sorted(forms.items()):
            if line_no not in name_lines:
                ok = _fail("the %s form of the sentinel (control line %d) did not trip on its own line"
                           % (form, line_no))
        # lines of the control marked `trips=<class>` must each trip that class by themselves:
        # the timestamp form of a date and a quoted tracker number are two that a narrower
        # pattern silently missed
        with open(control, "r", encoding="utf-8") as fh:
            for line_no, text in enumerate(fh, 1):
                m = re.search(r"trips=([a-z-]+)", text)
                if m and not any(h["path"] == "lib/crane/planted.ex" and h["line"] == line_no
                                 and h["class"] == m.group(1) for h in hits):
                    ok = _fail("control line %d did not trip %s on its own" % (line_no, m.group(1)))
        for cls in ("tracker-number", "incident-date", "session-label", "host-path"):
            if not any(h["path"] == "docs/planted.md" and h["class"] == cls for h in hits):
                ok = _fail("%s did not trip in docs/ (it must apply to every root)" % cls)
        if any(h["path"] == "docs/planted.md" and h["class"] == "model-id" for h in hits):
            ok = _fail("model-id tripped in docs/, which is outside its roots")
        if any(h["class"] == "incident-date" and h["match"] in DATE_LITERAL_EXEMPT for h in hits):
            ok = _fail("an exempt date literal was reported")
        if any(h["path"] == "NOTICE" for h in hits):
            ok = _fail("the copyright holder's own name was flagged in NOTICE")
        if not any(h["path"] == "lib/crane/holder.ex" and h["class"] == NAME_CLASS for h in hits):
            ok = _fail("the holder's name outside the attribution files was NOT flagged")
        if binary != ["priv/planted.bin"]:
            ok = _fail("the unscanned-binary report is %r, expected only priv/planted.bin" % binary)
        if ok:
            print("self-test: RED on the planted control as required (%d hits across %d classes, "
                  "%d name forms, holder exempt in NOTICE only, 1 unscanned binary reported)"
                  % (len(hits), len({h['class'] for h in hits}), len(forms)))
        return ok
    except GateError as e:
        return _fail(str(e))
    finally:
        shutil.rmtree(tmp, ignore_errors=True)
        shutil.rmtree(lists, ignore_errors=True)


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--self-test", action="store_true", help="plant the positive control, require RED")
    ap.add_argument("--json", action="store_true", help="machine-readable result")
    ap.add_argument("--root", default=REPO, help="tree to scan (default: this repository)")
    ap.add_argument("--names-file", default=os.environ.get("CRANE_RELEASE_NAMES"),
                    help="private plaintext words, one per line, kept OUTSIDE the repository "
                         "(default: $CRANE_RELEASE_NAMES)")
    ap.add_argument("--patterns-file", default=os.environ.get("CRANE_RELEASE_PATTERNS"),
                    help="private class<TAB>regex lines, kept OUTSIDE the repository "
                         "(default: $CRANE_RELEASE_PATTERNS)")
    ap.add_argument("--exclude", action="append", default=[], metavar="PATH",
                    help="a file or directory that is not published; left out of the scan (repeatable)")
    ap.add_argument("--summary", action="store_true",
                    help="print hit counts per class and per top-level directory instead of each hit")
    args = ap.parse_args(argv)

    if args.self_test:
        return 0 if self_test() else 2
    try:
        hashes = load_hashes(args.names_file)
        patterns = load_patterns(args.patterns_file)
    except GateError as e:
        print("literal-gate: BROKEN: %s" % e, file=sys.stderr)
        return 2
    if not os.path.isdir(args.root):
        print("literal-gate: BROKEN: no such directory: %s" % args.root, file=sys.stderr)
        return 2

    hits, binary = scan(args.root, hashes, patterns, tuple(args.exclude))
    note = lists_note(args.names_file, args.patterns_file)
    if args.json:
        print(json.dumps({"hits": hits, "unscanned_binary": binary, "summary": summarize(hits),
                          "private_lists_loaded": not note}, indent=1))
        return 1 if hits else 0
    if args.summary:
        s = summarize(hits)
        print("hits per class:")
        for k, v in s["by_class"].items():
            print("  %-22s %d" % (k, v))
        print("hits per top-level directory:")
        for k, v in s["by_directory"].items():
            print("  %-22s %d" % (k, v))
    else:
        for h in hits:
            print(f"{h['path']}:{h['line']}: {h['class']} '{h['match']}'")
    if binary:
        print("literal-gate: unscanned-binary (%d, not decodable as UTF-8 text): %s" % (len(binary), ", ".join(binary)))
    print(f"literal-gate: {'RED' if hits else 'GREEN'} ({len(hits)} hits){note}")
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main())
