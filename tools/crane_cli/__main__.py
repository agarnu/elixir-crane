# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""`python3 -m crane_cli <command> [args]`: the entry point the launcher calls."""

from __future__ import annotations

import os
import sys
from typing import List

from . import __version__

USAGE = """usage: python3 -m crane_cli <command> [args]

  setup               interactive wizard: writes crane.yaml and secrets/
  provider ...        add, test or remove a model provider
  validate            check crane.yaml (also checks that key files exist)
  export              write runtime/ from crane.yaml
  gateway             run the gateway (inside the gateway container)
  doctor              verify the install
  ask "<goal>"        submit a goal, wait, print the result
  chat                one message per line, on the operator's conversation
  inbox               what is waiting on you (decisions, board items, messages)
  decide <ref> assent|dissent [--reason ...]
                      record your decision on a sign-off
  status              short summary of the running node
  version             print the version
"""


def _optional_module(name: str):
    import importlib

    try:
        return importlib.import_module(f"crane_cli.{name}")
    except ModuleNotFoundError as e:
        if e.name in (f"crane_cli.{name}",):
            print(f"crane: this build has no '{name}' module; the command is unavailable. "
                  "Update the checkout and run ./crane build.", file=sys.stderr)
            return None
        raise


def cmd_validate(argv: List[str]) -> int:
    import argparse

    from . import config as C

    ap = argparse.ArgumentParser(prog="crane validate", description="Check crane.yaml.")
    ap.add_argument("--config", default="crane.yaml")
    ap.add_argument("--no-files", action="store_true", help="do not check that key files exist")
    a = ap.parse_args(argv)
    try:
        cfg = C.load(a.config)
    except C.ConfigError as e:
        print(f"validate: {e}", file=sys.stderr)
        return 1
    problems = C.validate(cfg, check_files=not a.no_files,
                          base_dir=os.path.dirname(os.path.abspath(a.config)))
    if problems:
        print(f"{a.config}: {len(problems)} problem(s):")
        for p in problems:
            print(f"  - {p}")
        return 1
    print(f"{a.config}: valid")
    return 0


def main(argv: List[str]) -> int:
    if not argv or argv[0] in ("-h", "--help", "help"):
        print(USAGE)
        return 0
    cmd, rest = argv[0], argv[1:]
    if cmd == "setup":
        mod = _optional_module("wizard")
        return 3 if mod is None else int(mod.main(rest) or 0)
    if cmd == "provider":
        mod = _optional_module("providers")
        return 3 if mod is None else int(mod.main(rest) or 0)
    if cmd == "validate":
        return cmd_validate(rest)
    if cmd == "export":
        from . import export
        return export.main(rest)
    if cmd == "gateway":
        from . import gateway
        return gateway.main(rest)
    if cmd == "doctor":
        from . import doctor
        return doctor.main(rest)
    if cmd in ("ask", "chat", "status", "wait-health", "inbox", "decide"):
        from . import client
        return {"ask": client.cmd_ask, "chat": client.cmd_chat, "status": client.cmd_status,
                "wait-health": client.cmd_wait_health, "inbox": client.cmd_inbox,
                "decide": client.cmd_decide}[cmd](rest)
    if cmd == "version":
        print(f"crane_cli {__version__}")
        return 0
    print(f"unknown command: {cmd}\n\n{USAGE}", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
