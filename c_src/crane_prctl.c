/* SPDX-License-Identifier: AGPL-3.0-only */
/* Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE. */

/*
 * crane_prctl — read and set the BEAM's own "dumpable" bit.
 *
 * PR_SET_DUMPABLE 0 makes /proc/<beam>/{environ,mem,io,...} root-owned and
 * refuses ptrace-mode access (PTRACE_MODE_READ) to every process without
 * CAP_SYS_PTRACE in the container's user namespace — i.e. to every
 * same-uid child, since crane runs as an unprivileged user with an empty
 * capability set. It needs no capability to set, and it is per-process (all
 * BEAM threads share the mm). It does NOT cover other processes that hold
 * the same environment (the container's init process, epmd,
 * erl_child_setup, inet_gethost); that is crane-fence's job, see
 * crane_fence.c.
 *
 * Exposed through Crane.Native.Prctl: get_dumpable/0, set_dumpable/1 (0|1).
 * Both return {ok, CurrentValue} read back after the call, or {error, Errno}.
 */
#include <erl_nif.h>
#include <errno.h>
#include <sys/prctl.h>

/* {ok, Value} with the dumpable bit as the kernel reports it now, or
 * {error, Errno}. Setters read back instead of echoing their argument, so
 * the caller sees the state that actually holds. */
static ERL_NIF_TERM read_back(ErlNifEnv *env)
{
    int v = prctl(PR_GET_DUMPABLE, 0, 0, 0, 0);
    if (v < 0)
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_int(env, errno));
    return enif_make_tuple2(env, enif_make_atom(env, "ok"), enif_make_int(env, v));
}

static ERL_NIF_TERM get_dumpable(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    (void)argc; (void)argv;
    return read_back(env);
}

/* Only 0 and 1 are accepted: other values (2, "suid_dumpable") change
 * core-dump ownership semantics this module has no business setting. */
static ERL_NIF_TERM set_dumpable(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[])
{
    int v;
    (void)argc;
    if (!enif_get_int(env, argv[0], &v) || (v != 0 && v != 1))
        return enif_make_badarg(env);
    if (prctl(PR_SET_DUMPABLE, v, 0, 0, 0) != 0)
        return enif_make_tuple2(env, enif_make_atom(env, "error"), enif_make_int(env, errno));
    return read_back(env);
}

static ErlNifFunc funcs[] = {
    {"get_dumpable", 0, get_dumpable, 0},
    {"set_dumpable", 1, set_dumpable, 0},
};

ERL_NIF_INIT(Elixir.Crane.Native.Prctl, funcs, NULL, NULL, NULL, NULL)
