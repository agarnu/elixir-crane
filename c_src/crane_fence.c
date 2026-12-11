/* SPDX-License-Identifier: AGPL-3.0-only */
/* Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE. */

/*
 * crane-fence — exec a command inside a Landlock domain.
 *
 *     crane-fence -- <bin> [args...]
 *
 * Why: crane's secrets live in the environment of EVERY long-lived process
 * in its container, not only the BEAM's: the container's init process, epmd,
 * erl_child_setup and inet_gethost are all started with the same
 * environment. Making the BEAM non-dumpable (crane_prctl.c) protects the
 * BEAM alone. Landlock confines ptrace-mode access by DOMAIN, not by owner:
 * a process inside a domain cannot ptrace — and therefore cannot open
 * /proc/<pid>/environ or /proc/<pid>/mem of — any process outside it
 * (security/landlock/task.c, hook_ptrace_access_check in the kernel
 * source). So a child exec'd through this wrapper cannot read any of
 * those, dumpable or not. A Landlock domain is inherited across execve and
 * by every descendant, and cannot be left or widened.
 *
 * What the fence allows and denies: the ruleset handles ONE filesystem
 * access right, LANDLOCK_ACCESS_FS_MAKE_BLOCK, and grants no rule for it,
 * so creating block devices is denied; an unprivileged process without
 * CAP_MKNOD could not do that anyway. The right is chosen only because
 * Landlock requires a ruleset to handle at least one access right to
 * create a domain at all. Files, network and signals are untouched — this
 * is a fence around other processes' memory, not a filesystem sandbox
 * (that is priv/sandbox_exec.py's job, for code_act and scripts).
 *
 * Fails closed: every failure exits 96/97/98 with a one-line JSON status on
 * stderr that starts with {"crane_fence":, before the target ever runs; a
 * fence that did not arm must never read as a fence that did.
 *
 *   96   bad usage
 *   97   Landlock unavailable, or any step of arming it failed
 *   98   the domain was armed but the probe below shows it is not in force
 *   127  the final execvp failed (the exec target could not be started)
 *
 * After restrict_self it PROBES the domain: /proc/<ppid>/environ (the
 * parent is erl_child_setup under a BEAM port, or the caller's shell) must
 * now be refused. A readable parent environ is exit 98.
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

#ifndef SYS_landlock_create_ruleset
#define SYS_landlock_create_ruleset 444
#endif
#ifndef SYS_landlock_restrict_self
#define SYS_landlock_restrict_self 446
#endif
#define LL_CREATE_RULESET_VERSION (1U << 0)
#define LL_ACCESS_FS_MAKE_BLOCK (1ULL << 11)

/* ABI-1 layout; the kernel accepts the smaller struct from every later ABI.
 * Only handled_access_fs exists there, which is all this program needs. */
struct ll_ruleset_attr { uint64_t handled_access_fs; };

/* Print the one-line JSON failure status on stderr and return `code`, to be
 * returned straight from main. `what` is a fixed string, never user data. */
static int fail(int code, const char *what, int err)
{
    dprintf(2, "{\"crane_fence\":{\"error\":\"%s\",\"errno\":%d}}\n", what, err);
    return code;
}

int main(int argc, char **argv)
{
    if (argc < 3 || strcmp(argv[1], "--") != 0)
        return fail(96, "usage: crane-fence -- <bin> [args...]", 0);

    /* A NULL attr with the VERSION flag returns the kernel's Landlock ABI
     * number, or fails if Landlock is absent or disabled. Fatal: without
     * Landlock there is no fence, and running the target unfenced would
     * look the same to the caller as running it fenced. */
    long abi = syscall(SYS_landlock_create_ruleset, NULL, 0, LL_CREATE_RULESET_VERSION);
    if (abi < 1)
        return fail(97, "landlock unavailable", errno);

    struct ll_ruleset_attr attr = { .handled_access_fs = LL_ACCESS_FS_MAKE_BLOCK };
    long fd = syscall(SYS_landlock_create_ruleset, &attr, sizeof attr, 0);
    if (fd < 0)
        return fail(97, "landlock_create_ruleset", errno);
    /* restrict_self requires no_new_privs (or CAP_SYS_ADMIN); it also stops a
     * setuid binary the target execs from gaining privilege. */
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0)
        return fail(97, "no_new_privs", errno);
    if (syscall(SYS_landlock_restrict_self, fd, 0) != 0)
        return fail(97, "landlock_restrict_self", errno);
    close((int)fd);

    /* Verify rather than trust the return value: after restrict_self the
     * parent is outside the domain, so opening or reading its environ must
     * now fail (EACCES from the ptrace check). If both succeed the fence is
     * not in force and the target must not run. */
    char probe[64];
    snprintf(probe, sizeof probe, "/proc/%d/environ", (int)getppid());
    int pfd = open(probe, O_RDONLY | O_CLOEXEC);
    if (pfd >= 0) {
        char b;
        ssize_t n = read(pfd, &b, 1);
        close(pfd);
        if (n >= 0)
            return fail(98, "probe: parent environ readable after restrict_self", 0);
    }

    /* The domain survives the exec; only returns on failure. */
    execvp(argv[2], &argv[2]);
    return fail(127, "execvp", errno);
}
