# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.JobQueueScopeTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.JobQueue

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp registrant!(job_id, scope) do
    parent = self()

    pid =
      spawn_link(fn ->
        {:ok, _} = Registry.register(Crane.JobRegistry, job_id, scope)
        send(parent, {:registered, job_id})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:registered, ^job_id}
    pid
  end

  test "active_in_scope/1 lists exactly the scope's running jobs" do
    scope = uid("scope")
    other = uid("scope")

    j1 = uid("job")
    j2 = uid("job")
    j3 = uid("job")

    registrant!(j1, scope)
    registrant!(j2, scope)
    registrant!(j3, other)

    assert Enum.sort(JobQueue.active_in_scope(scope)) == Enum.sort([j1, j2])
    assert JobQueue.active_in_scope(other) == [j3]
    assert JobQueue.active_in_scope?(scope)
    refute JobQueue.active_in_scope?(uid("empty"))
  end

  test "quiescence: entries vanish with their worker process" do
    scope = uid("scope")
    job = uid("job")
    pid = registrant!(job, scope)

    assert JobQueue.active_in_scope?(scope)

    ref = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}

    assert wait_until(fn -> not JobQueue.active_in_scope?(scope) end),
           "registry entry survived its process"
  end

  test "scope_of_job/1: running job answers its scope; unknown job falls back to job_id" do
    scope = uid("scope")
    job = uid("job")
    registrant!(job, scope)

    assert JobQueue.scope_of_job(job) == scope
    ghost = uid("ghost")
    assert JobQueue.scope_of_job(ghost) == ghost
  end

  defp wait_until(fun, tries \\ 50) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        wait_until(fun, tries - 1)
    end
  end
end
