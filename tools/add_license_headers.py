#!/usr/bin/env python3
# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""Put the licence header at the top of every source file, idempotently.

  python3 tools/add_license_headers.py           # insert where missing
  python3 tools/add_license_headers.py --check   # exit 1 and list files without it

Covered: *.ex / *.exs under lib/, config/, test/; *.py under tools/ and priv/; *.c / *.h
under c_src/ (the same two lines as C comments). The header goes first, after a shebang or
a Python encoding line if the file has one, followed by one blank line. A file that
already carries the SPDX line within its first five lines is left alone, so a second run
changes nothing; a file that carries a DIFFERENT SPDX licence is never rewritten, only
reported, because it is someone else's code under its own terms.
"""
from __future__ import annotations

import argparse
import os
import re
import sys

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

SPDX = "SPDX-License-Identifier: AGPL-3.0-only"
COPYRIGHT = ("Copyright (C) 2026 the elixir-crane authors. "
             "Additional terms under section 7 apply: see NOTICE.")
HEADER_LINES = {
    "hash": ("# " + SPDX, "# " + COPYRIGHT),
    "c": ("/* " + SPDX + " */", "/* " + COPYRIGHT + " */"),
}
# (top-level directories, extensions, comment style)
TARGETS = (
    (("lib", "config", "test"), (".ex", ".exs"), "hash"),
    (("tools", "priv"), (".py",), "hash"),
    (("c_src",), (".c", ".h"), "c"),
)
SKIP_DIR_NAMES = {".git", "_build", "deps", "node_modules", "__pycache__"}
SKIP_PATHS = {"test/gate_fixtures", "tools/tests/gate_fixtures"}
HEAD_WINDOW = 5
ENCODING_LINE = re.compile(r"^[ \t\f]*#.*?coding[:=][ \t]*[-\w.]+")
ANY_SPDX = re.compile(r"SPDX-License-Identifier:\s*(\S+)")


def target_files(root: str):
    """(relative path, comment style) of every file that must carry the header."""
    for tops, exts, style in TARGETS:
        for top in tops:
            base = os.path.join(root, top)
            for dirpath, dirnames, filenames in os.walk(base):
                rel_dir = os.path.relpath(dirpath, root).replace(os.sep, "/")
                dirnames[:] = sorted(d for d in dirnames
                                     if d not in SKIP_DIR_NAMES and rel_dir + "/" + d not in SKIP_PATHS)
                for fn in sorted(filenames):
                    if fn.endswith(exts):
                        yield rel_dir + "/" + fn, style


def header_state(text: str) -> str:
    """'ok' (has the AGPL SPDX line near the top), 'other' (a different SPDX licence), or 'missing'."""
    for line in text.splitlines()[:HEAD_WINDOW]:
        m = ANY_SPDX.search(line)
        if m:
            return "ok" if m.group(1).rstrip("*/ ").strip() == "AGPL-3.0-only" else "other"
    return "missing"


def with_header(text: str, style: str) -> str:
    """text with the header inserted after any shebang / encoding line; unchanged if present."""
    if header_state(text) != "missing":
        return text
    nl = "\r\n" if "\n" in text and text.split("\n", 1)[0].endswith("\r") else "\n"
    lines = text.splitlines(keepends=True)
    keep = 0
    if lines and lines[0].startswith("#!"):
        keep = 1
    if style == "hash" and len(lines) > keep and keep < 2 and ENCODING_LINE.match(lines[keep]):
        keep += 1
    prefix = "".join(lines[:keep])
    if prefix and not prefix.endswith(("\n", "\r")):
        prefix += nl
    header = nl.join(HEADER_LINES[style]) + nl + nl
    return prefix + header + "".join(lines[keep:])


def check(root: str) -> tuple[list[str], list[str]]:
    """(paths missing the header, paths carrying a different SPDX licence)."""
    missing, other = [], []
    for rel, _style in target_files(root):
        try:
            with open(os.path.join(root, rel), encoding="utf-8") as fh:
                state = header_state(fh.read())
        except (OSError, UnicodeDecodeError):
            state = "missing"
        if state == "missing":
            missing.append(rel)
        elif state == "other":
            other.append(rel)
    return missing, other


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--check", action="store_true", help="change nothing; exit 1 listing files without the header")
    ap.add_argument("--root", default=REPO)
    a = ap.parse_args(argv)

    missing, other = check(a.root)
    for rel in other:
        print("different SPDX licence, left alone: %s" % rel)
    if a.check:
        for rel in missing:
            print("missing licence header: %s" % rel)
        print("license-headers: %d file(s) missing, %d with another licence" % (len(missing), len(other)))
        return 1 if (missing or other) else 0
    changed = 0
    for rel, style in target_files(a.root):
        if rel not in missing:
            continue
        path = os.path.join(a.root, rel)
        try:
            with open(path, encoding="utf-8", newline="") as fh:
                text = fh.read()
        except (OSError, UnicodeDecodeError) as e:
            print("cannot read as UTF-8, not changed: %s (%s)" % (rel, e))
            continue
        new = with_header(text, style)
        if new != text:
            with open(path, "w", encoding="utf-8", newline="") as fh:
                fh.write(new)
            changed += 1
            print("added licence header: %s" % rel)
    print("license-headers: %d file(s) changed" % changed)
    return 0


if __name__ == "__main__":
    sys.exit(main())
