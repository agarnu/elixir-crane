# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Switches.AuditorScheduleSwitchTest do
  use ExUnit.Case, async: false

  alias Crane.Auditor.Scheduler

  setup do
    saved = Application.fetch_env(:crane, :auditor_scheduler)

    on_exit(fn ->
      case saved do
        {:ok, v} -> Application.put_env(:crane, :auditor_scheduler, v)
        :error -> Application.delete_env(:crane, :auditor_scheduler)
      end
    end)

    :ok
  end

  defp start do
    test = self()

    start_supervised!(
      {Scheduler,
       [
         name: nil,
         initial_delay_ms: 10,
         tick_ms: 20,
         docket_every_ms: 0,
         functioning_every_ms: 0,
         request_fn: fn scope, opts ->
           send(test, {:requested, scope, opts})
           {:ok, "audit-1"}
         end,
         pending_fn: fn -> [%{id: "item-1"}] end
       ]},
      id: :"switch_sched_#{System.unique_integer([:positive])}"
    )
  end

  test "schedule off: the committee does not convene itself, even on a stray tick" do
    Application.put_env(:crane, :auditor_scheduler, false)
    pid = start()
    assert Scheduler.status(pid).enabled == false
    send(pid, :tick)
    refute_receive {:requested, _, _}, 150
  end

  test "schedule off: an audit called by the operator still opens" do
    Application.put_env(:crane, :auditor_scheduler, false)
    pid = start()
    assert {:ok, "audit-1"} = Scheduler.run_now(pid, :docket_review)
    assert_received {:requested, :global, opts}
    assert opts[:kind] == :docket_review
    assert opts[:trigger].source == :operator
  end

  test "schedule on: the reviews open by themselves" do
    Application.put_env(:crane, :auditor_scheduler, true)
    start()
    assert_receive {:requested, :global, opts}, 2_000
    assert opts[:trigger].source == :schedule
  end
end
