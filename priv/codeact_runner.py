# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

"""
CodeAct persistent Python runner — spawned by Crane.CodeactRunner as an
Elixir Port subprocess, one instance per Crane.Tools.CodeAct tool call.

Protocol: newline-delimited JSON.
  request:  {"op": "exec", "code": str, "capabilities": [str],
             "timeout_ms": int, "max_output_chars": int}
  response: {"ok": bool, "stdout": str, "stderr": str,
             "exception": str|null, "final_answer": str|null,
             "denied": [{"construct": str, "requires": str|null}]}
  startup:  {"ready": true, "python": "3.x.y", "landlock": {...}} emitted
            once before the request loop starts. `landlock` reports what the
            interpreter actually restricted itself to (see below); the
            Elixir side REFUSES a sandboxed run whose banner does not say
            the scope is in force — a missing sandbox must never read as a
            working one.

Arguments (after the script path; `-I` keeps sys.argv intact):
  --sandbox=workspace|none   default workspace. `none` skips Landlock
                             entirely (the :locked, mandate-gated mode).
  --write-roots=/a:/b        colon-separated directories the sandbox may
                             write under (Crane.Permissions.Workspace).
  --net=deny|allow           default deny: no TCP connect/bind at all.
                             `allow` is what the "network" capability maps
                             to; the container egress firewall still bounds it.
  --caps=a,b                 the capabilities this runner's job holds, fixed
                             for its life. Absent or empty means none:
                             without "subprocess" the runtime refuses every
                             process start (see PROCESS ENFORCEMENT below),
                             whichever code asks.
  shutdown: stdin EOF (Port closed on the Elixir side) ends the loop.

Security posture (see Crane.Tools.CodeAct moduledoc for the full model):

  1. STRUCTURAL (the real controls, not defeatable from generated code):
     - The process is launched with a scoped environment (Crane.CodeactRunner
       unsets everything but PATH/HOME/HOSTNAME/container) — there are no
       secret env vars in this process to read, however creative the code.
     - The container itself is the perimeter (mounts, firewall, no
       privileges). Nothing here extends it.
     - fd hygiene (below): generated code cannot write to the protocol pipe
       or read protocol input, so it cannot forge observations upstream.
     - LANDLOCK: before the first request is read, the interpreter
       restricts ITSELF with a Landlock ruleset (unprivileged,
       kernel-enforced, inherited by anything it spawns, irreversible for
       the life of the process):
         * filesystem: read (+execute, only when the job holds the
           "subprocess" capability) under the system and data roots only
           (/usr /lib /lib64 /bin /sbin /etc /opt /app /data /tmp /audit
           $HOME — never /proc, /sys, /run, /root: a same-uid
           /proc/<beam>/environ holds crane's full secret set, and /run
           holds the broker sockets).

           READ THAT LAST CLAUSE NARROWLY. Excluding /run stops this
           process from READING the broker sockets' directory; it does NOT
           stop it from CONNECTING to them. Landlock's filesystem rules
           never see unix-socket connect, and its `scoped` field covers
           ABSTRACT unix sockets only — the brokers use pathname sockets,
           so open() and listdir() under an ungranted tree raise EACCES
           while connect() to a pathname AF_UNIX socket in that same tree
           still succeeds. What keeps generated code off the brokers is the
           caller token they require, which lives in the BEAM's
           environment and is stripped from this process by
           Crane.CodeactRunner.scoped_env/0 before it ever starts.

           Read+WRITE only under the write roots the Elixir side passes
           (Crane.Permissions.Workspace). Everything else, such as souls,
           governance and audit data, is not writable, whatever the code
           says.
         * execute: without the "subprocess" capability the execute right
           is granted under NO root, read or write, so every
           execve/execveat of a file fails in the kernel (EACCES),
           including routes that get round the audit hook in 3. The banner
           says which: `"exec": "denied" | "allowed"`, and
           Crane.CodeactRunner.sandboxed?/2 refuses a run whose banner does
           not match the capability.
         * network (ABI >= 4): no TCP connect or bind unless --net=allow.
         * scope (ABI >= 6): no signals to processes outside the domain
           (os.kill(<beam pid>) is EPERM — same uid, so it would otherwise
           work), no abstract unix sockets outside it.
       Because the filesystem scope is enforced by the kernel, not by
       inspecting the code, Crane.Tools.CodeAct can carry a :trusted base
       reach (:code_exec_sandboxed) instead of :locked. It needs a kernel
       with Landlock and works in a rootless container with no added
       capabilities.

  2. HEURISTIC (defense-in-depth, same posture as ShellExec's blocklist —
     an AST scan is enumerable and bypassable by a sufficiently determined
     construct; it exists to make the DEFAULT capability grant honest, not
     to be the security boundary):
     - always denied: env access (os.environ & friends — moot given the
       structural scrub, kept so the model gets a clear denial instead of a
       silent empty environment), ctypes, importlib/__import__, eval/exec/
       compile, and the indirection builtins (getattr/setattr/delattr/
       globals/locals/vars/__builtins__) — all AST-scan evasion vectors:
       they can reach gated callables that the Name/Attribute scan never
       sees.
     - denied without the "subprocess" capability: subprocess/multiprocessing/
       pty imports, os.system/popen/fork/exec*/spawn*.
     - denied without the "network" capability: socket/http/urllib/requests/
       ftplib/smtplib/xmlrpc/ssl imports. (The container egress firewall is
       the actual network perimeter either way.)

  3. RUNTIME: what the scan cannot see, the interpreter refuses where it
     happens. Without the
     "subprocess" capability (--caps), every process start is refused by an
     audit hook armed before the first request, whatever code asked; source
     the job's own code compiles, or runs through runpy/timeit/code, and
     every file run with the sanctioned `run_file(path)`, goes through the
     same guard as a block. See PROCESS ENFORCEMENT and "File-borne and
     runtime-compiled code" below, and the limits stated there.

fd hygiene at startup: the real stdout/stdin fds are dup()ed to private
descriptors used exclusively for protocol I/O, then /dev/null is dup2()ed
over fds 0 and 1. Generated code that does os.write(1, ...) or input()
reaches /dev/null, never the protocol pipe.
"""

import ast
import ctypes
import errno
import io
import json
import os
import signal
import sys
import time
import traceback
from contextlib import redirect_stderr, redirect_stdout

# ── fd hygiene (must run before anything else writes to stdout) ────────────
_proto_out = os.fdopen(os.dup(1), "w", buffering=1)
_proto_in = os.fdopen(os.dup(0), "r")
_devnull_w = os.open(os.devnull, os.O_WRONLY)
_devnull_r = os.open(os.devnull, os.O_RDONLY)
os.dup2(_devnull_w, 1)
os.dup2(_devnull_r, 0)
sys.stdin = open(os.devnull, "r")

# ── arguments ──────────────────────────────────────────────────────────────


def _parse_args(argv):
    opts = {"sandbox": "workspace", "write_roots": [], "net": "deny", "caps": []}
    for arg in argv:
        if arg.startswith("--sandbox="):
            opts["sandbox"] = arg.split("=", 1)[1]
        elif arg.startswith("--write-roots="):
            opts["write_roots"] = [p for p in arg.split("=", 1)[1].split(":") if p]
        elif arg.startswith("--net="):
            opts["net"] = arg.split("=", 1)[1]
        elif arg.startswith("--caps="):
            opts["caps"] = [c for c in arg.split("=", 1)[1].split(",") if c]
    # The kernel half of PROCESS ENFORCEMENT. Without the
    # "subprocess" capability the Landlock ruleset grants the execute right
    # nowhere, so no program can be started from this process or anything it
    # forks, by any route, even one that gets round the audit hook below.
    opts["exec"] = "allow" if "subprocess" in opts["caps"] else "deny"
    return opts


_OPTS = _parse_args(sys.argv[1:])

# ── Landlock self-restriction ──────────────────────────────────────────────
#
# Applied ONCE, here, before the namespace is built and before any request
# is read. Everything the runner itself still needs afterwards is either
# already open (the protocol fds, /dev/null) or under a read root (the
# stdlib). ctypes is imported by the RUNNER for this and is still denied
# to generated code by the AST guard below — the guard is a heuristic
# layer over the structural one, not the other way round.
#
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


_LANDLOCK = _landlock_apply(_OPTS)

# ── Exec syscalls, refused by seccomp ──────────────────────────────────────
#
# Landlock's execute right (above) governs files reached by a PATH. A memfd
# has none: a static ELF written into memfd_create() and run with
# execveat(fd, "", AT_EMPTY_PATH) starts even with the execute right granted
# nowhere (a dynamic one does not, only because its ld.so is a path). So, for a job without "subprocess", a seccomp filter
# also makes execve and execveat themselves fail with EACCES, whatever they
# point at; any syscall from a non-native ABI (i386 int 0x80, x32) fails the
# same way, so a 32-bit execve number is no way round it. Applied once, here,
# unprivileged (PR_SET_NO_NEW_PRIVS is already set), to every thread (TSYNC),
# inherited by every fork, and irremovable. With "subprocess" held it is not
# installed. Both kernel layers are reported in the banner (`exec`,
# `exec_syscalls`) and Crane.CodeactRunner.sandboxed?/2 requires both.

_SYS_seccomp = 317
_SECCOMP_SET_MODE_FILTER, _SECCOMP_FILTER_FLAG_TSYNC = 1, 1
_AUDIT_ARCH_X86_64 = 0xC000003E
_X32_SYSCALL_BIT = 0x40000000
_NR_execve, _NR_execveat = 59, 322


class _SockFilter(ctypes.Structure):
    _fields_ = [("code", ctypes.c_uint16), ("jt", ctypes.c_uint8), ("jf", ctypes.c_uint8),
                ("k", ctypes.c_uint32)]


class _SockFprog(ctypes.Structure):
    _fields_ = [("len", ctypes.c_uint16), ("filter", ctypes.POINTER(_SockFilter))]


def _seccomp_deny_exec(opts, landlock):
    """Install the seccomp filter that makes execve/execveat fail with EACCES.

    Returns "denied" / "allowed" / "unavailable: <why>" for the banner. Only
    "denied" and "allowed" mean the state matches the job's capability;
    anything else is reported as unavailable so the Elixir side refuses to
    treat the sandbox as armed.

    The filter is classic BPF over seccomp_data: a non-x86_64 architecture
    is refused outright (so an i386 int 0x80 call cannot reach a 32-bit
    execve number), then the x32 syscall range, execve and execveat are
    refused, and every other syscall is allowed."""
    if opts.get("exec", "allow") != "deny":
        return "allowed"
    if os.uname().machine != "x86_64":
        return "unavailable: syscall numbers known for x86_64 only (machine %s)" % os.uname().machine
    if not landlock.get("enabled"):
        # NO_NEW_PRIVS is set by the Landlock step; without it the kernel
        # refuses an unprivileged filter. --sandbox=none lands here.
        return "unavailable: no Landlock domain (%s)" % (landlock.get("error"),)
    ld_w_abs, jeq_k, jge_k, ret_k = 0x20, 0x15, 0x35, 0x06
    allow, deny = 0x7FFF0000, 0x00050000 | errno.EACCES   # SECCOMP_RET_ALLOW, RET_ERRNO|EACCES
    prog = [
        (ld_w_abs, 0, 0, 4),                    # 0: A = seccomp_data.arch
        (jeq_k, 1, 0, _AUDIT_ARCH_X86_64),      # 1: native ABI -> 3
        (ret_k, 0, 0, deny),                    # 2: i386 / anything else: refused
        (ld_w_abs, 0, 0, 0),                    # 3: A = seccomp_data.nr
        (jge_k, 3, 0, _X32_SYSCALL_BIT),        # 4: x32 ABI -> 8
        (jeq_k, 2, 0, _NR_execve),              # 5: execve -> 8
        (jeq_k, 1, 0, _NR_execveat),            # 6: execveat -> 8
        (ret_k, 0, 0, allow),                   # 7
        (ret_k, 0, 0, deny),                    # 8
    ]
    try:
        arr = (_SockFilter * len(prog))(*[_SockFilter(*i) for i in prog])
        fprog = _SockFprog(len(prog), arr)
        libc = ctypes.CDLL(None, use_errno=True)
        if libc.syscall(_SYS_seccomp, _SECCOMP_SET_MODE_FILTER, _SECCOMP_FILTER_FLAG_TSYNC,
                        ctypes.byref(fprog)) != 0:
            return "unavailable: seccomp failed (errno %d)" % ctypes.get_errno()
        return "denied"
    except Exception as exc:  # noqa: BLE001 — reported in the banner, never hidden
        return "unavailable: seccomp setup raised %r" % (exc,)


_LANDLOCK["exec_syscalls"] = _seccomp_deny_exec(_OPTS, _LANDLOCK)

# ── PROCESS ENFORCEMENT ────────────────────────────────────────────────────
#
# A text scan reads only the code it is HANDED. Without further enforcement,
# a job lacking the `subprocess` capability could still start a process
# without any scanned block saying so: a file written in one block and run
# with `runpy.run_path` in the next; `from os import system`;
# `from builtins import exec`; `timeit.timeit("import subprocess; ...")`;
# or `_posixsubprocess.fork_exec`, which is invisible even to the audit
# record below because CPython raises no audit event for it. "This job may
# not start processes" would be a statement about the text of the block,
# not about the process.
#
# So the refusal sits where the process starts, not where the code is
# read. When the job does not hold "subprocess" (fixed at launch, --caps),
# the runner, before its first request:
#
#   1. installs `_refuse_process` as the FIRST audit hook. It raises on
#      every audited process start (subprocess.Popen, os.system, os.exec*,
#      os.spawn*, os.posix_spawn*, os.fork, os.forkpty), on every native-
#      code entry ctypes offers, and on the interpreter-introspection calls
#      that would find the objects replaced in 2. A hook that raises aborts
#      the operation and stops later hooks, so the observing hook `_audit`
#      never records a refused start as a started process (the
#      `restriction_passed` row stays a signal of something that got past).
#      Its decisions read only constants compiled into its own code: there
#      is no flag, set or capability list a block could rebind to turn it
#      off, and no block holds a reference to the hook itself. (`__code__`
#      assignment is deliberately not refused: numpy rewrites its own
#      functions' code on import, and the two replaced functions below hold
#      no original worth swapping code into.)
#   2. closes the one unaudited start: `_posixsubprocess.fork_exec` is
#      replaced by a refusal, every built-in module is loaded now and
#      `_imp.create_builtin` replaced too, so a fresh copy of the original
#      cannot be rebuilt (a single call to `_imp.create_builtin` would
#      otherwise return a working fork_exec). No reference to either original is
#      kept anywhere a block can read.
#   3. refuses ctypes' native entry points (dlopen, dlsym, raw addresses)
#      when JOB code calls them: libc's system() or fork() start a process
#      that raises no audit event. Library code (numpy, scipy, the import
#      machinery: anything under the interpreter's read-only library paths
#      or /app) keeps its own use of ctypes.
#
# With "subprocess" held, none of this is installed and nothing changes.
#
# What this is NOT: a kernel guarantee. It is enforcement inside the same
# interpreter as the code it constrains, which is far harder to get round
# than a text scan and is route-independent for every route tried, but a
# program determined to rebuild native-call machinery from interpreter
# internals is out of its reach. That is what the kernel half is for: the
# same --caps decision removes Landlock's execute right from every root
# (_parse_args, _landlock_apply) and installs a seccomp filter failing
# execve/execveat (_seccomp_deny_exec; a memfd has no path, so Landlock
# alone would let a static ELF run from one). A route that does get past
# this hook still cannot run a program: for example ctypes called from code
# whose co_filename was forged to a stdlib path (via builtins.compile in a
# submitted block, or code.replace in an imported module) could run a
# program without the kernel layers and gets EACCES with them. Each layer
# covers the other: the kernel cannot see a bare fork() (same program, same
# scope), which this hook refuses; this hook trusts a frame's filename,
# which the kernel does not read at all.

_RUNTIME_DENIED = []
_HOLDS_SUBPROCESS = "subprocess" in _OPTS["caps"]


class SandboxRefusal(PermissionError):
    """Raised inside a running block when the runtime refuses an act."""


def _block_line():
    """The line of the submitted block (or file run with run_file) that
    led to a refusal: the innermost frame of job code on the stack."""
    try:
        f = sys._getframe(2)
        while f is not None:
            name = f.f_code.co_filename
            if name == "<codeact>":
                return f.f_lineno
            f = f.f_back
    except Exception:
        pass
    return None


def _record_refusal(construct, requires=None, **extra):
    try:
        entry = {"construct": construct, "requires": requires, "line": _block_line(),
                 "where": "runtime"}
        entry.update(extra)
        # At most 20 per block (a loop of refused calls would otherwise fill
        # the response); the cut is marked by a last entry that says so.
        if entry in _RUNTIME_DENIED:
            return
        if len(_RUNTIME_DENIED) < 20:
            _RUNTIME_DENIED.append(entry)
        elif len(_RUNTIME_DENIED) == 20:
            _RUNTIME_DENIED.append({"construct": "(further refusals in this block not listed: cap of 20)",
                                    "requires": None, "line": None, "where": "runtime"})
    except Exception:
        pass


def _trusted_prefixes():
    """Where library code lives: the interpreter's own library paths (with
    -I, sys.path holds nothing else), crane's shipped tree under /app, and
    the frozen import machinery. All read-only to a sandboxed job; the
    write roots are taken out in case a root ever sits under one of these.
    Fixed at launch, before any request, as a tuple of strings."""
    roots = [os.path.realpath(r) for r in _OPTS["write_roots"]]
    out = []
    for p in list(sys.path) + ["/app"]:
        if not p or not os.path.isabs(p):
            continue
        real = os.path.realpath(p)
        if any(real == r or real.startswith(r + os.sep) or r.startswith(real + os.sep) for r in roots):
            continue
        for q in {p, real}:
            out.append(q.rstrip(os.sep) + os.sep)
    return tuple(sorted(set(out)))


_TRUSTED = _trusted_prefixes()


def _arm_process_enforcement():
    import _imp
    import _posixsubprocess
    import warnings

    with warnings.catch_warnings():
        warnings.simplefilter("ignore")  # e.g. 'spwd' is deprecated; not ours to report
        for name in sys.builtin_module_names:
            if name not in sys.modules:
                try:
                    __import__(name)
                except Exception:
                    pass

    def fork_exec(*_a, **_k):
        _record_refusal("process start: _posixsubprocess.fork_exec (refused at run time)",
                        "subprocess")
        raise SandboxRefusal("code sandbox: starting a process needs the 'subprocess' "
                             "capability, which this job does not hold.")

    def create_builtin(spec, *_a, **_k):
        _record_refusal("built-in module rebuild: " + str(getattr(spec, "name", "?")) +
                        " (refused at run time)")
        raise ImportError("code sandbox: re-creating a built-in module is refused in this sandbox.")

    # The hook. Defined here and handed only to sys.addaudithook, so no
    # block holds a reference to it (the interpreter's hook list is not
    # readable from Python, and gc introspection by job code is refused
    # below). Every value its DECISIONS read is a literal of its own code or
    # a value captured in this closure at launch, never a runner global a
    # block could rebind (`sys.modules["__main__"].len = ...` would
    # otherwise reach it). Recording reads runner globals; tampering with
    # those can only lose a record or change which exception is raised, and
    # any exception aborts the act.
    import ctypes as _ct

    _type, _str, _getframe = type, str, sys._getframe
    trusted = _TRUSTED + ("<frozen ",)
    ctypes_dir = os.path.dirname(os.path.realpath(_ct.__file__)) + os.sep
    del _ct

    def _from_job_code():
        # The nearest frame that is not ctypes' own Python: job code unless
        # it is library code (a block is "<codeact>", a file under the write
        # workspace or anywhere else a job could have put it is not trusted).
        f = _getframe(2)
        while f is not None:
            name = f.f_code.co_filename
            if not name.startswith(ctypes_dir):
                return not name.startswith(trusted)
            f = f.f_back
        return False

    def _refuse_process(event, args):
        if event in {"subprocess.Popen", "os.system", "os.exec", "os.spawn", "os.posix_spawn",
                     "os.fork", "os.forkpty", "os.startfile"}:
            _record_refusal("process start: " + event + " (refused at run time)", "subprocess")
            raise SandboxRefusal(
                "code sandbox: starting a process (" + event + ") needs the 'subprocess' "
                "capability, which this job does not hold. Refused where the process starts, "
                "whatever code asked.")
        # ctypes reaches C directly: libc's system()/fork()/execve() start a
        # process no audit event sees. numpy and scipy use ctypes
        # themselves, so the refusal is for JOB code calling it, not for a
        # library doing its own work.
        if event in {"ctypes.dlopen", "ctypes.dlsym", "ctypes.dlsym/handle", "ctypes.call_function",
                     "ctypes.cdata", "ctypes.cdata/buffer", "ctypes.PyObj_FromPtr",
                     "ctypes.addressof", "ctypes.string_at", "ctypes.wstring_at"} \
                and _from_job_code():
            _record_refusal("native code: " + event + " (refused at run time)", "subprocess")
            raise SandboxRefusal("code sandbox: calling native code through ctypes needs the "
                                 "'subprocess' capability, which this job does not hold.")
        if event in {"gc.get_objects", "gc.get_referrers", "gc.get_referents"} and _from_job_code():
            _record_refusal("interpreter introspection: " + event + " (refused at run time)")
            raise SandboxRefusal("code sandbox: " + event + " is refused here.")
        if event == "import" and args:
            name = args[0]
            if _type(name) is not _str or name in {"_posixsubprocess", "_imp"}:
                _record_refusal("import " + _str.__str__(name) + " (refused at run time)",
                                "subprocess" if name == "_posixsubprocess" else None)
                raise ImportError("code sandbox: importing that module is refused here.")

    _posixsubprocess.fork_exec = fork_exec
    _imp.create_builtin = create_builtin
    sys.addaudithook(_refuse_process)


if not _HOLDS_SUBPROCESS:
    # ctypes was needed for Landlock and seccomp only; the runner's own handles to it go
    # now (the module itself stays importable: numpy and scipy need it).
    del _RulesetAttr, _PathBeneath, _SockFilter, _SockFprog, ctypes
    _arm_process_enforcement()

# ── AST capability guard ───────────────────────────────────────────────────

# Modules gated by the import scan. `_ctypes` and `_imp` are the C halves of
# the two always-denied modules: `import _imp` would otherwise reach the
# import machinery with no refusal. `_posixsubprocess` is subprocess's own C
# half, and its fork_exec starts a process that not even the audit record
# sees (see PROCESS ENFORCEMENT above).
_ALWAYS_DENIED_MODULES = {"ctypes", "_ctypes", "importlib", "_imp"}
_SUBPROCESS_MODULES = {"subprocess", "multiprocessing", "pty", "_posixsubprocess"}
_NETWORK_MODULES = {
    "socket", "http", "urllib", "requests", "ftplib", "smtplib",
    "xmlrpc", "ssl", "telnetlib", "poplib", "imaplib",
}
# attribute/function names always denied (env access + dynamic-exec evasion)
#
# The second group (getattr..__builtins__) closes two bypasses of the
# capability gate that the first group alone leaves open:
#
#   getattr(os, "sys" + "tem")     — reaches a gated callable without ever
#                                    producing an ast.Attribute node named
#                                    "system", so the attribute scan below
#                                    never sees it.
#   __builtins__["__import__"]     — reaches the import machinery through a
#                                    Subscript, which is neither a Name nor
#                                    an Attribute node.
#
# globals()/locals()/vars() are denied for the same reason and not because
# they are dangerous in themselves: each returns a mapping from which
# __builtins__ can be pulled, reconstituting the second bypass.
#
# This does not make the AST scan a security boundary — it remains
# enumerable and defeatable, as the moduledoc says. It closes the two
# bypasses that would make the DEFAULT capability grant dishonest, which is
# the specific job this layer has.
_ALWAYS_DENIED_NAMES = {
    "eval", "exec", "compile", "__import__",
    "getattr", "setattr", "delattr", "globals", "locals", "vars", "__builtins__",
}
_ALWAYS_DENIED_ATTRS = {"environ", "environb", "getenv", "putenv", "unsetenv"}
# os.* attrs that spawn processes — require "subprocess"
_SUBPROCESS_ATTRS = {"system", "popen", "fork", "forkpty", "posix_spawn", "posix_spawnp"}
# Read-only dunder attributes allowed past the class rule: a module's name,
# version, docstring or file path are common in ordinary code. Each is a
# plain value, not a route anywhere: none is a function, a mapping of
# globals, a type or a frame. Exactly these four. The escape family
# (__class__, __globals__, __subclasses__, __dict__, __builtins__, __mro__,
# __code__, __closure__ ...) stays refused as a class.
_READONLY_DUNDERS = {"__name__", "__version__", "__doc__", "__file__"}
# A from-import binds a module attribute to a bare name, so `from os import
# system` and `from builtins import exec` reached what `os.system` and
# `exec` are refused for.
# A star-import from these modules binds the same names wholesale.
_STAR_GATED = {"os": "subprocess", "posix": "subprocess", "pty": "subprocess", "builtins": None}


def _guard(code, capabilities):
    """Return (tree, denials). denials is a list of {construct, requires, line}.

    `line` is the 1-based source line of the refused construct, so the
    refusal's record can quote the line itself instead of the whole block
    (`Crane.Jobs.RestrictionRefusal`). A refused import also
    carries `use_line`, the first later line that uses the imported name:
    the import says what was reached for, the use says what for.
    """
    tree = ast.parse(code)
    denials = []
    caps = set(capabilities)
    node = None

    def deny(construct, requires=None):
        entry = {"construct": construct, "requires": requires,
                 "line": getattr(node, "lineno", None)}
        if isinstance(node, (ast.Import, ast.ImportFrom)):
            bound = {(a.asname or a.name.split(".")[0]) for a in node.names}
            uses = [n.lineno for n in ast.walk(tree)
                    if isinstance(n, ast.Name) and n.id in bound
                    and n.lineno > node.lineno]
            if uses:
                entry["use_line"] = min(uses)
        denials.append(entry)

    for node in ast.walk(tree):
        if isinstance(node, (ast.Import, ast.ImportFrom)):
            names = (
                [a.name for a in node.names]
                if isinstance(node, ast.Import)
                else [node.module or ""]
            )
            for name in names:
                top = name.split(".")[0]
                if top in _ALWAYS_DENIED_MODULES:
                    deny(f"import {top}")
                elif top in _SUBPROCESS_MODULES and "subprocess" not in caps:
                    deny(f"import {top}", "subprocess")
                elif top in _NETWORK_MODULES and "network" not in caps:
                    deny(f"import {top}", "network")
            if isinstance(node, ast.ImportFrom):
                # The imported NAMES are attribute reads under another
                # spelling: same rule as `.name` below.
                top = (node.module or "").split(".")[0]
                for alias in node.names:
                    if alias.name == "*":
                        if top in _STAR_GATED:
                            need = _STAR_GATED[top]
                            if need is None:
                                deny(f"from {top} import *")
                            elif need not in caps:
                                deny(f"from {top} import * (process spawn)", need)
                        continue
                    hit = _attr_rule(alias.name, caps)
                    if hit:
                        deny(f"from {node.module} import {alias.name}{hit[0]}", hit[1])
        elif isinstance(node, ast.Attribute):
            # Any dunder attribute access, denied as a CLASS rather than by
            # enumerating members. Every classic Python-sandbox escape is a
            # chain of these: __globals__ off any function reaches the exec
            # namespace's injected builtins mapping, and
            # __class__/__mro__/__subclasses__ walks to some other module's
            # globals and reads the mapping from there. Either would let
            # code import subprocess and run a command with no subprocess
            # capability granted.
            #
            # A rule ("no dunder attributes") rather than a list is the
            # point: a list is exactly what such bypasses walk around, and
            # the escape family has far more members than anyone reliably
            # enumerates. Legitimate CodeAct code loses very little — every
            # dunder worth calling has a non-dunder spelling (len(x), not
            # x.__len__()).
            #
            # Four read-only names are let through (_READONLY_DUNDERS).
            hit = _attr_rule(node.attr, caps)
            if hit:
                deny(f".{node.attr}{hit[0]}", hit[1])
        elif isinstance(node, ast.Name) and node.id in _ALWAYS_DENIED_NAMES:
            deny(node.id)

    return tree, denials


def _attr_rule(attr, caps):
    """The attribute rule, shared by `x.attr` and `from m import attr`.
    Returns (construct suffix, requires) or None when the name is allowed."""
    if attr.startswith("__") and attr.endswith("__"):
        return None if attr in _READONLY_DUNDERS else (" (dunder attribute access)", None)
    if attr in _ALWAYS_DENIED_ATTRS:
        return (" (environment access)", None)
    # `.compile`: `re.compile` and `py_compile.compile` must not be refused
    # just because the builtin `compile` shares the name. The bare name
    # `compile` stays refused; the attribute is allowed, and the one object
    # it could be dangerous on, the builtin itself (`builtins.compile`), is
    # caught where it runs instead: every source handed to the builtin
    # compile by the job's own code is put through this guard at that
    # moment (`_scan_runtime_source`). Which object `x` is cannot be known
    # from the text, so the check sits where it can be known.
    if attr in _ALWAYS_DENIED_NAMES and attr != "compile":
        return ("", None)
    if attr in _SUBPROCESS_ATTRS and "subprocess" not in caps:
        return (" (process spawn)", "subprocess")
    if attr.startswith(("execv", "execl", "spawnv", "spawnl")) and "subprocess" not in caps:
        return (" (process spawn)", "subprocess")
    return None


# ── Side-effect record ─────────────────────────────────────────────────────
#
# What a block DID outside its own memory: files it opened for writing,
# removed, renamed or truncated; processes it spawned; sockets it connected.
# The response carries it as `side_effects` (a list, or null for none), and
# `Crane.Tools.CodeAct`'s manifest declares that key as its effect's
# `confirm`: a block that changed something is an effect `EffectLedger`
# records, so an identical re-run is refused (for example the same file
# written four times); a block that only read or computed records nothing,
# and re-running it (a poll, a re-read) is never refused.
#
# Read from the interpreter's own audit events (PEP 578), so it is what the
# block actually did, not what its text looks like. Recorded only while a
# block executes, and not from inside the import system (a module's cache
# write on first import is not the block's effect). This is an accounting
# of accidents, not a boundary — Landlock and the AST guard are the
# boundary; a block determined to hide a write from this list can.

_EFFECTS = {"on": False, "list": [], "existed": set(), "reads": []}
_EFFECT_CAP = 20
# The files a block READ, so an identical re-run whose
# input changed (the source was edited, a new page arrived) is told apart
# from a redundant one. Paths only; `Crane.Tools.CodeAct` fingerprints them
# after the block (minus the files the block itself changed — a block that
# feeds on its own output must not make every re-run look "new").
_READ_CAP = 50
_WRITE_FLAGS = os.O_WRONLY | os.O_RDWR | os.O_APPEND | os.O_CREAT | os.O_TRUNC
_FS_EVENTS = {
    "os.remove": "remove", "os.rmdir": "remove", "shutil.rmtree": "remove",
    "os.rename": "rename", "os.truncate": "write", "os.link": "write", "os.symlink": "write",
}
_PROCESS_EVENTS = {"subprocess.Popen", "os.system", "os.exec", "os.posix_spawn", "os.spawn",
                   "os.fork", "os.forkpty"}
_NETWORK_EVENTS = {"socket.connect", "socket.sendto", "socket.sendmsg"}


def _in_import():
    f = sys._getframe(2)
    while f is not None:
        if f.f_code.co_filename.startswith("<frozen importlib"):
            return True
        f = f.f_back
    return False


def _note_effect(kind, target):
    entry = {"kind": kind, "target": str(target)[:300]}
    if entry not in _EFFECTS["list"] and len(_EFFECTS["list"]) < _EFFECT_CAP:
        if kind in ("remove", "rename"):
            # Checked again after the block: removed means it was there.
            _EFFECTS["existed"].add(entry["target"]) if os.path.lexists(entry["target"]) else None
        _EFFECTS["list"].append(entry)


def _note_read(path):
    p = os.fsdecode(path)[:300]
    if p not in _EFFECTS["reads"] and len(_EFFECTS["reads"]) < _READ_CAP:
        _EFFECTS["reads"].append(p)


def _audit(event, args):
    if not _EFFECTS["on"]:
        return
    try:
        if event == "open":
            path, mode, flags = (tuple(args) + (None, None, None))[:3]
            writes = (isinstance(flags, int) and flags & _WRITE_FLAGS) or \
                (isinstance(mode, str) and any(c in mode for c in "wax+"))
            if writes and path != os.devnull and not _in_import():
                _note_effect("write", path)
            elif not writes and isinstance(path, (str, bytes)) and not _in_import():
                _note_read(path)
        elif event in _FS_EVENTS:
            if not _in_import():
                _note_effect(_FS_EVENTS[event], args[0] if args else "")
        elif event in _PROCESS_EVENTS:
            _note_effect("process", args[0] if args else event)
        elif event in _NETWORK_EVENTS:
            _note_effect("network", args[1] if len(args) > 1 else event)
    except Exception:
        # An audit hook that raises would fail the audited call itself.
        pass


def _landed(entry, since):
    """Audit events fire BEFORE the operation, so an attempt the kernel
    refused (a Landlock-denied write, a remove of a missing file) is in the
    list too. Keep only what the filesystem shows happened: a written path
    that exists and changed during the block, a removed or renamed-away path
    that is gone. Process and network entries cannot be checked after the
    fact and are kept (both are capability-gated)."""
    kind, target = entry["kind"], entry["target"]
    try:
        if kind == "write":
            # A directory "opened for writing" is O_TMPFILE: an unnamed file
            # that never outlives the block.
            return not os.path.isdir(target) and os.stat(target).st_mtime >= since - 1.0
        if kind in ("remove", "rename"):
            return target in _EFFECTS["existed"] and not os.path.lexists(target)
    except OSError:
        return False
    return True


def _net_effects(entries, since):
    # A path the block created and removed again (a temp file) is no change.
    written = {e["target"] for e in entries if e["kind"] == "write"}
    return [e for e in entries
            if _landed(e, since) and not (e["kind"] == "remove" and e["target"] in written)]


sys.addaudithook(_audit)


# ── File-borne and runtime-compiled code meets the same guard ──────────────
#
# Two ways in, one guard (`_guard`, the function every submitted block goes
# through, with the request's own capabilities):
#
#   * `run_file(path)` — the SANCTIONED way to run a Python file. Without
#     it, a job that has just written a file has no legitimate way to run
#     it (subprocess, exec and importlib are all refused) and ends up
#     pasting the file into a block. `run_file` reads the file inside the kernel
#     scope, scans ALL of it before ANY of it runs, and runs it as
#     `__main__` only if nothing is refused. Not a lighter path: the same
#     function, the same capability list, plus the run-time refusals below.
#   * the builtin `compile`, when the code calling it is the job's own (a
#     block, a file under the write workspace, a file run with run_file),
#     or is one of the standard-library helpers that compile a string or
#     file for you (runpy, timeit, code, codeop, pdb, bdb, cProfile, profile,
#     trace, doctest). This is what lets `.compile` be an allowed attribute
#     (see `_attr_rule`): `re.compile` never reaches here, `builtins.compile(text)`
#     does, and its text is scanned like a block. It also makes
#     `runpy.run_path(file)` scan the file exactly as `run_file` does.
#
# Deliberately NOT scanned: a plain `import` of a module from the write
# workspace. Jobs legitimately put a write-workspace directory on sys.path
# to import their own helper modules, and such modules may use constructs
# the guard refuses (importlib, os.environ). Scanning imports would break
# them; the process refusal above holds for imported code all the same.

_STDLIB_DIR = os.path.dirname(os.path.realpath(os.__file__))
_SOURCE_RUNNERS = {os.path.join(_STDLIB_DIR, n + ".py") for n in
                   ("runpy", "timeit", "code", "codeop", "pdb", "bdb", "cProfile", "profile",
                    "trace", "doctest", "pkgutil")} | {"<frozen runpy>"}  # 3.11 freezes runpy
_RUNNER_FILE = os.path.realpath(__file__)
_WRITE_ROOTS = [os.path.realpath(r) for r in _LANDLOCK.get("write_roots") or []]
_RUN_FILES = set()
_CURRENT = {"caps": [], "scanning": False}


def _under_write_root(path):
    try:
        real = os.path.realpath(path)
    except Exception:
        return False
    return real != _RUNNER_FILE and any(real == r or real.startswith(r + os.sep) for r in _WRITE_ROOTS)


def _is_job_code(filename):
    if filename == "<codeact>":
        return True
    if not filename or filename.startswith("<"):
        return False
    return filename in _RUN_FILES or _under_write_root(filename)


def _scan_text(source, label):
    """Put `source` through the block guard. Raises SandboxRefusal, with
    every refused construct recorded, when anything is refused."""
    if isinstance(source, (bytes, bytearray, memoryview)):
        source = bytes(source).decode("utf-8", "replace")
    elif isinstance(source, ast.AST):
        source = ast.unparse(source)
    elif not isinstance(source, str):
        return
    try:
        _tree, denials = _guard(source, _CURRENT["caps"])
    except SyntaxError:
        return  # compile/run raises its own, clearer, SyntaxError
    if denials:
        for d in denials:
            _record_refusal(d["construct"], d.get("requires"), source=label,
                            source_line=d.get("line"), source_use_line=d.get("use_line"))
        raise SandboxRefusal(
            "code sandbox: " + label + " was not run — it uses " +
            ", ".join(sorted({d["construct"] for d in denials})) +
            ". Code from a file or a string is checked by the same rules as a submitted block.")


def _scan_runtime_source(event, args):
    if _CURRENT["scanning"]:
        return
    if event == "compile" and args:
        try:
            caller = sys._getframe(1).f_code.co_filename
        except Exception:
            return
        if caller == _RUNNER_FILE:
            return
        if _is_job_code(caller) or caller in _SOURCE_RUNNERS:
            filename = args[1] if len(args) > 1 else None
            label = repr(filename) if isinstance(filename, str) else "compiled text"
            _CURRENT["scanning"] = True
            try:
                _scan_text(args[0], label)
            finally:
                _CURRENT["scanning"] = False
    elif event in ("marshal.load", "marshal.loads"):
        # Bytecode skips the source scan entirely; a job has no use for it.
        try:
            caller = sys._getframe(1).f_code.co_filename
        except Exception:
            return
        if caller != _RUNNER_FILE and (_is_job_code(caller) or caller in _SOURCE_RUNNERS):
            _record_refusal("loading compiled bytecode (" + event + ", refused at run time)")
            raise SandboxRefusal("code sandbox: loading compiled bytecode is refused; run the "
                                 "source file with run_file(path) instead.")


sys.addaudithook(_scan_runtime_source)


def run_file(path, argv=None):
    """Run a Python source file, checked by the same rules as a block.

    The whole file is scanned first; if anything in it is refused, none of
    it runs and the refusal names the file and line. It runs as `__main__`
    (so `if __name__ == "__main__":` blocks run), with `sys.argv` set to
    [path] + argv, in its own globals, which are returned."""
    p = os.path.realpath(os.fspath(path))
    if p.endswith((".pyc", ".pyo")):
        _record_refusal("run_file of compiled bytecode " + repr(p))
        raise SandboxRefusal("code sandbox: run_file runs Python source, not compiled bytecode.")
    import tokenize
    with open(p, "rb") as f:
        encoding, _ = tokenize.detect_encoding(f.readline)
        f.seek(0)
        source = f.read().decode(encoding)
    _CURRENT["scanning"] = True
    try:
        _scan_text(source, repr(p))
    finally:
        _CURRENT["scanning"] = False
    _RUN_FILES.add(p)
    code = compile(source, p, "exec", dont_inherit=True)
    import builtins
    globs = {"__name__": "__main__", "__file__": p, "__builtins__": builtins}
    saved_argv = sys.argv
    sys.argv = [p] + [str(a) for a in (argv or [])]
    try:
        exec(code, globs)  # noqa: S102 — scanned above, same guard as a block
    except SystemExit as e:
        if e.code not in (None, 0):
            raise RuntimeError(f"{p} exited with status {e.code!r}") from None
    finally:
        sys.argv = saved_argv
    return globs


# ── Persistent namespace ───────────────────────────────────────────────────

_FINAL = {}


def final_answer(text):
    """Terminate the CodeAct loop with a result summary."""
    _FINAL["answer"] = str(text)


def _build_namespace():
    import collections
    import csv
    import datetime
    import functools
    import hashlib
    import itertools
    import math
    import pathlib
    import random
    import re
    import statistics
    import textwrap
    import time

    ns = {
        "os": os, "sys": sys, "re": re, "json": json, "math": math,
        "time": time, "datetime": datetime, "pathlib": pathlib,
        "Path": pathlib.Path, "textwrap": textwrap, "hashlib": hashlib,
        "collections": collections, "itertools": itertools,
        "functools": functools, "csv": csv, "statistics": statistics,
        "random": random, "final_answer": final_answer, "run_file": run_file,
    }
    return ns


_namespace = _build_namespace()
_protected = dict(_namespace)


class _Timeout(Exception):
    pass


def _alarm_handler(signum, frame):
    raise _Timeout()


signal.signal(signal.SIGALRM, _alarm_handler)


def _execute(req):
    code = req.get("code", "")
    capabilities = req.get("capabilities", [])
    timeout_ms = int(req.get("timeout_ms", 30000))
    max_chars = int(req.get("max_output_chars", 6000))

    try:
        tree, denials = _guard(code, capabilities)
    except SyntaxError:
        return {
            "ok": False, "stdout": "", "stderr": "",
            "exception": traceback.format_exc(limit=2),
            "final_answer": None, "denied": [],
        }

    if denials:
        return {
            "ok": False, "stdout": "", "stderr": "", "exception": None,
            "final_answer": None, "denied": denials,
        }

    # Restore protected names the previous block may have clobbered
    for k, v in _protected.items():
        if _namespace.get(k) is not v:
            _namespace[k] = v
    _FINAL.pop("answer", None)
    _CURRENT["caps"] = list(capabilities)
    _CURRENT["scanning"] = False
    _RUNTIME_DENIED.clear()

    stdout_buf, stderr_buf = io.StringIO(), io.StringIO()
    exc_text = None

    _EFFECTS["list"] = []
    _EFFECTS["existed"] = set()
    _EFFECTS["reads"] = []
    started = time.time()
    signal.alarm(max(1, (timeout_ms + 999) // 1000))
    try:
        compiled = compile(tree, "<codeact>", "exec")
        _EFFECTS["on"] = True
        with redirect_stdout(stdout_buf), redirect_stderr(stderr_buf):
            exec(compiled, _namespace)  # noqa: S102
    except _Timeout:
        exc_text = f"execution timed out after {timeout_ms}ms"
    except SystemExit:
        exc_text = "SystemExit intercepted — use final_answer() to end the task"
    except BaseException:
        exc_text = traceback.format_exc(limit=8)
    finally:
        _EFFECTS["on"] = False
        signal.alarm(0)

    def trunc(s):
        return s if len(s) <= max_chars else s[:max_chars] + f"\n[...truncated at {max_chars} chars]"

    # A refusal made while the block ran (a process start, or a file or
    # string that failed the guard) is reported like a scan refusal,
    # even if the block caught the exception and carried on: the block did
    # not do what it was written to do, and the refusal is a row.
    runtime_denied = list(_RUNTIME_DENIED)
    _RUNTIME_DENIED.clear()

    return {
        "ok": exc_text is None and not runtime_denied,
        "stdout": trunc(stdout_buf.getvalue()),
        "stderr": trunc(stderr_buf.getvalue()),
        "exception": exc_text,
        "final_answer": _FINAL.get("answer"),
        "denied": runtime_denied,
        "side_effects": _net_effects(_EFFECTS["list"], started) or None,
        "reads": list(_EFFECTS["reads"]),
    }


def main():
    _proto_out.write(json.dumps({"ready": True, "python": sys.version.split()[0],
                                 "landlock": _LANDLOCK}) + "\n")
    _proto_out.flush()

    for line in _proto_in:
        line = line.strip()
        if not line:
            continue
        try:
            req = json.loads(line)
        except json.JSONDecodeError:
            resp = {"ok": False, "stdout": "", "stderr": "",
                    "exception": "runner: malformed request JSON",
                    "final_answer": None, "denied": []}
            _proto_out.write(json.dumps(resp) + "\n")
            _proto_out.flush()
            continue

        if req.get("op") == "exit":
            break

        resp = _execute(req)
        _proto_out.write(json.dumps(resp) + "\n")
        _proto_out.flush()


if __name__ == "__main__":
    main()
