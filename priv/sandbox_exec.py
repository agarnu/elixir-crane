# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""
Generic Landlock launcher — the sandbox half of Crane.Tools.CodeAct's
runner, factored so it can front ANY interpreter on the image.

    python3 -I priv/sandbox_exec.py --write-roots=/a:/b --net=deny|allow \
        -- <interpreter> [interpreter args...] <script> [script args...]

What it does, in order, before the target ever runs:

  1. Restrict THIS process with the same Landlock ruleset priv/codeact_runner.py
     applies (the Landlock section below is a copy of that file's, and the
     two must be kept identical): read/execute under the system and data roots
     only (never /proc, /sys, /run, /root); read+write only under
     --write-roots; no TCP unless --net=allow; no signals to processes
     outside the domain; PR_SET_NO_NEW_PRIVS (so a setuid binary the
     target could exec gains nothing).
  2. Verify the scope is in force by probing it — open('/proc/self/status')
     must raise PermissionError — and exit 97 with a JSON status line on
     stderr if it is not. A sandbox that silently failed to arm must read
     as failure, not as a working sandbox (the codeact runner's own rule).
  3. execv the interpreter. Landlock domains are inherited across execve
     and by every descendant, and cannot be widened by any of them, so the
     target and anything it spawns stay inside the scope for life.

Why a launcher and not a per-language runner: the Landlock scope is what
makes generated code a :trusted act; it lives in the kernel and knows
nothing about the language, so the ONE thing a new runtime needs is to be
exec'd from inside the domain. Runtime-specific escape vectors (perl -e,
sh builtins) never leave the scope because the scope is not
language-aware either.

Exit codes (each with a one-line JSON status on stderr under the key
"sandbox_exec"; the target never runs after any of them):
  96  bad arguments, interpreter not found, or the final exec failed
  97  the Landlock scope could not be armed (Landlock unavailable, ruleset
      or restrict_self failed, or TCP could not be restricted on a kernel
      older than Landlock ABI 4 when --net=deny)
  98  the scope probe found /proc still readable after restrict_self

Arguments after the script path (`-I` keeps sys.argv intact):
  --write-roots=/a:/b   colon-separated dirs the target may write under
  --net=deny|allow      default deny
  --                    everything after it is the exec target
Environment: whatever the caller passed — Crane.ScriptRunner scrubs it to
PATH/HOME/HOSTNAME/container exactly as Crane.CodeactRunner does.
"""

import ctypes
import json
import os
import sys


def _parse_args(argv):
    """Parse --write-roots/--net and the exec target after `--`. Any
    unknown argument or a missing target exits 96 before anything runs."""
    opts = {"write_roots": [], "net": "deny", "target": None}
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--":
            opts["target"] = argv[i + 1:]
            break
        if arg.startswith("--write-roots="):
            opts["write_roots"] = [p for p in arg.split("=", 1)[1].split(":") if p]
        elif arg.startswith("--net="):
            opts["net"] = arg.split("=", 1)[1]
        else:
            _fail(96, {"error": "unknown argument %r" % arg})
        i += 1
    if not opts["target"]:
        _fail(96, {"error": "no exec target after --"})
    # The scope is the point; a caller asking for none gets a refusal, not
    # an unsandboxed exec (unlike codeact_runner's --sandbox=none, which is a
    # separately mandate-gated mode of THAT tool).
    opts["sandbox"] = "workspace"
    return opts


def _fail(code, status):
    """Report `status` as one JSON line on stderr and exit at once with
    `code`. Every failure path ends here, so the target never runs unless
    the scope is verified."""
    sys.stderr.write(json.dumps({"sandbox_exec": status}) + "\n")
    sys.stderr.flush()
    os._exit(code)


# ── Landlock (a copy of the same section of priv/codeact_runner.py) ────────

# Landlock ABI levels used (the highest the running kernel reports wins;
# a lower ABI simply handles fewer access rights):
#   1  the base filesystem rights (execute, read, write, make_*, ...)
#   2  + refer (cross-directory rename/link)
#   3  + truncate
#   4  + TCP bind/connect
#   5  + ioctl on device files
#   6  + scoping of abstract unix sockets and signals
# The fields of the ruleset attribute struct grew with the ABI, hence the
# `size` computed below: the kernel rejects a struct larger than it knows.

_SYS_landlock_create_ruleset = 444
_SYS_landlock_add_rule = 445
_SYS_landlock_restrict_self = 446
_PR_SET_NO_NEW_PRIVS = 38
_LANDLOCK_CREATE_RULESET_VERSION = 1
_LANDLOCK_RULE_PATH_BENEATH = 1

_FS_EXECUTE, _FS_WRITE_FILE, _FS_READ_FILE, _FS_READ_DIR = 1 << 0, 1 << 1, 1 << 2, 1 << 3
_FS_V1_ALL = (1 << 13) - 1          # execute..make_sym
_FS_REFER, _FS_TRUNCATE, _FS_IOCTL_DEV = 1 << 13, 1 << 14, 1 << 15
_NET_BIND_TCP, _NET_CONNECT_TCP = 1 << 0, 1 << 1
_SCOPE_ABSTRACT_UNIX_SOCKET, _SCOPE_SIGNAL = 1 << 0, 1 << 1

# Read-only roots: what the interpreter and generated code may READ and
# execute. Deliberately an allow-list of top-level trees (Landlock has no
# deny rule), so anything unlisted — /proc, /sys, /run, /root, /var, a
# future mount — is unreadable until someone adds it here. `/data` is
# granted per child so the auditor's private store stays out, matching
# Crane.Tools.FileRead's own deny-list.
_READ_ROOTS = ["/usr", "/lib", "/lib64", "/bin", "/sbin", "/etc", "/opt", "/app", "/tmp", "/audit"]
_DATA_ROOT = "/data"
_DATA_EXCLUDED = {"auditor"}


class _RulesetAttr(ctypes.Structure):
    _fields_ = [
        ("handled_access_fs", ctypes.c_uint64),
        ("handled_access_net", ctypes.c_uint64),
        ("scoped", ctypes.c_uint64),
    ]


class _PathBeneath(ctypes.Structure):
    _pack_ = 1
    _fields_ = [("allowed_access", ctypes.c_uint64), ("parent_fd", ctypes.c_int32)]


def _landlock_apply(opts):
    """Restrict this process with a Landlock ruleset and report what held.

    Returns the banner dict: enabled/fs (the filesystem scope is armed),
    abi (kernel Landlock ABI), net ("denied" | "allowed" | "unavailable",
    a three-way value so a kernel that cannot restrict TCP never reads as
    one that did), scope (signal and abstract-socket scoping), exec
    ("allowed" | "denied"), write_roots (those actually granted) and error.
    Any failure leaves enabled False with `error` set and returns without
    having restricted anything; callers treat that as fatal."""
    status = {"enabled": False, "abi": 0, "fs": False, "net": False, "scope": False,
              "exec": None, "write_roots": [], "error": None}
    if opts["sandbox"] == "none":
        status["error"] = "sandbox=none requested"
        return status

    try:
        libc = ctypes.CDLL(None, use_errno=True)
        abi = libc.syscall(_SYS_landlock_create_ruleset, None, 0, _LANDLOCK_CREATE_RULESET_VERSION)
        if abi < 1:
            status["error"] = "landlock unavailable (errno %d)" % ctypes.get_errno()
            return status
        status["abi"] = abi

        handled_fs = _FS_V1_ALL
        if abi >= 2:
            handled_fs |= _FS_REFER
        if abi >= 3:
            handled_fs |= _FS_TRUNCATE
        if abi >= 5:
            handled_fs |= _FS_IOCTL_DEV
        handled_net = (_NET_BIND_TCP | _NET_CONNECT_TCP) if (abi >= 4 and opts["net"] != "allow") else 0
        scoped = (_SCOPE_ABSTRACT_UNIX_SOCKET | _SCOPE_SIGNAL) if abi >= 6 else 0

        attr = _RulesetAttr(handled_fs, handled_net, scoped)
        size = 8 if abi < 4 else (16 if abi < 6 else 24)
        ruleset = libc.syscall(_SYS_landlock_create_ruleset, ctypes.byref(attr), size, 0)
        if ruleset < 0:
            status["error"] = "create_ruleset failed (errno %d)" % ctypes.get_errno()
            return status

        # EXECUTE: a caller whose job may not start
        # processes passes opts["exec"] = "deny" and the right is granted
        # NOWHERE. It stays in handled_fs (it is bit 0 of _FS_V1_ALL), so
        # "granted nowhere" means every execve/execveat of a file in the
        # filesystem fails in the kernel with EACCES, whatever Python-level
        # check was or was not got round first. Shared libraries are still
        # mapped (dlopen is open+mmap, not execute), so numpy/scipy/PIL load.
        # A caller that passes nothing (priv/sandbox_exec.py, whose whole job
        # is to exec its target) keeps execute under the read and write roots.
        exec_ok = opts.get("exec", "allow") != "deny"
        read_access = (_FS_EXECUTE if exec_ok else 0) | _FS_READ_FILE | _FS_READ_DIR
        write_access = handled_fs if exec_ok else handled_fs & ~_FS_EXECUTE  # every right the ABI can express, inside the write root

        def allow(path, access):
            if not os.path.isdir(path):
                return False
            fd = os.open(path, os.O_PATH | os.O_CLOEXEC)
            try:
                pb = _PathBeneath(access, fd)
                return libc.syscall(_SYS_landlock_add_rule, ruleset, _LANDLOCK_RULE_PATH_BENEATH,
                                    ctypes.byref(pb), 0) == 0
            finally:
                os.close(fd)

        for root in _READ_ROOTS:
            allow(root, read_access)
        home = os.environ.get("HOME")
        if home and home not in ("/", "/root"):
            allow(home, read_access)
        if os.path.isdir(_DATA_ROOT):
            for child in os.listdir(_DATA_ROOT):
                if child not in _DATA_EXCLUDED:
                    allow(os.path.join(_DATA_ROOT, child), read_access)
        # /dev: read and write existing device nodes (urandom, null), never
        # create anything there.
        allow("/dev", _FS_READ_FILE | _FS_WRITE_FILE | _FS_READ_DIR)

        granted = []
        for root in opts["write_roots"]:
            if allow(root, write_access):
                granted.append(root)
        status["write_roots"] = granted

        if libc.prctl(_PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0:
            status["error"] = "prctl(NO_NEW_PRIVS) failed (errno %d)" % ctypes.get_errno()
            os.close(ruleset)
            return status
        if libc.syscall(_SYS_landlock_restrict_self, ruleset, 0) != 0:
            status["error"] = "restrict_self failed (errno %d)" % ctypes.get_errno()
            os.close(ruleset)
            return status
        os.close(ruleset)

        # `net` is a three-way fact, not a boolean, so "the kernel cannot
        # restrict TCP" (ABI < 4) can never be read as "TCP is restricted".
        net = "denied" if handled_net else ("allowed" if opts["net"] == "allow" else "unavailable")
        status.update({"enabled": True, "fs": True, "net": net, "scope": scoped != 0,
                       "exec": "allowed" if exec_ok else "denied"})
        return status
    except Exception as exc:  # noqa: BLE001 — reported in the banner, never hidden
        status["error"] = "landlock setup raised: %r" % (exc,)
        return status


# ── main ───────────────────────────────────────────────────────────────────


def main():
    """Arm the scope, verify it, then replace this process with the target."""
    opts = _parse_args(sys.argv[1:])
    status = _landlock_apply(opts)
    if not (status.get("enabled") and status.get("fs")):
        _fail(97, status)
    if opts["net"] != "allow" and status.get("net") != "denied":
        _fail(97, dict(status, error="tcp could not be restricted (ABI < 4)"))
    # Probe the scope rather than trust the return value: /proc is outside
    # every read root, so a readable /proc/self/status means the ruleset
    # did not take.
    try:
        with open("/proc/self/status"):
            pass
        _fail(98, dict(status, error="scope probe: /proc readable after restrict_self"))
    except PermissionError:
        pass
    target = opts["target"]
    interp = target[0]
    path = interp if os.path.sep in interp else _which(interp)
    if path is None:
        _fail(96, {"error": "interpreter not found: %r" % interp})
    env = dict(os.environ)
    env["CRANE_SANDBOX"] = json.dumps({"landlock": status, "write_roots": status.get("write_roots", [])})
    try:
        os.execve(path, [interp] + target[1:], env)
    except OSError as exc:
        _fail(96, {"error": "exec failed: %r" % (exc,)})


def _which(name):
    """Resolve a bare interpreter name on PATH (the stdlib `shutil.which`
    is avoided so the launcher imports as little as possible)."""
    for d in os.environ.get("PATH", "/usr/bin:/bin").split(os.pathsep):
        p = os.path.join(d, name)
        if os.path.isfile(p) and os.access(p, os.X_OK):
            return p
    return None


if __name__ == "__main__":
    main()
