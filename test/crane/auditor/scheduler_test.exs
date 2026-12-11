# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.SchedulerTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Auditor.Scheduler

  defp start(opts) do
    test = self()

    defaults = [
      name: nil,
      enabled: true,
      initial_delay_ms: 20,
      tick_ms: 30,
      docket_every_ms: 0,
      functioning_every_ms: 0,
      request_fn: fn scope, opts ->
        send(test, {:requested, scope, opts})
        {:ok, "audit-s"}
      end,
      pending_fn: fn -> [%{id: "dk-1"}] end
    ]

    start_supervised!({Scheduler, Keyword.merge(defaults, opts)},
      id: :"sched_#{System.unique_integer([:positive])}"
    )
  end

  test "ticks open a docket review (when items are pending) and a functioning review" do
    start([])
    assert_receive {:requested, :global, docket_opts}, 2_000
    assert docket_opts[:kind] in [:docket_review, :general_functioning]
    assert_receive {:requested, :global, other}, 2_000
    kinds = Enum.sort([docket_opts[:kind], other[:kind]])
    assert kinds == [:docket_review, :general_functioning]
    assert Enum.find([docket_opts, other], &(&1[:kind] == :docket_review))[:items] == ["dk-1"]

    assert Enum.find([docket_opts, other], &(&1[:kind] == :docket_review))[:trigger].source ==
             :schedule
  end

  test "an empty docket skips the docket review; run_now fires on demand" do
    pid = start(enabled: false, pending_fn: fn -> [] end)
    refute_receive {:requested, _, _}, 100
    assert {:skip, :nothing_pending} = Scheduler.run_now(pid, :docket_review)
    assert {:ok, "audit-s"} = Scheduler.run_now(pid, :general_functioning)
    assert_received {:requested, :global, opts}
    assert opts[:kind] == :general_functioning
  end

  test "disabled: no timer, nothing fires" do
    pid = start(enabled: false)
    refute_receive {:requested, _, _}, 150
    assert Scheduler.status(pid).enabled == false
  end
end
