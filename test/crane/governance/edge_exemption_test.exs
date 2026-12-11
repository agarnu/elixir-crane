# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.EdgeExemptionTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Governance.EdgeExemption, as: EE

  describe "edge?/1" do
    test "a root job — neither signal present — is the edge" do
      assert EE.edge?(%{})
      assert EE.edge?(%{"channel" => "engineer", "goal" => "hi"})
      assert EE.edge?(%{delegation_depth: 0, parent_job: nil})
    end

    test "either signal alone marks a descendant" do
      refute EE.edge?(%{"delegation_depth" => 1})
      refute EE.edge?(%{delegation_depth: 4})
      refute EE.edge?(%{"parent_job" => "job-7"})
      refute EE.edge?(%{parent_job: "job-7"})
    end

    test "a fork-reset depth does not launder a descendant back to the edge" do
      refute EE.edge?(%{"delegation_depth" => 0, "parent_job" => "job-parent"})
    end

    test "both key conventions, and a stringified depth" do
      refute EE.edge?(%{"delegation_depth" => "2"})
      assert EE.edge?(%{"delegation_depth" => "0"})
      assert EE.edge?(%{"delegation_depth" => "not-a-number"})
    end
  end

  describe "exempt?/2" do
    test "interactive AND edge, both required" do
      assert EE.exempt?("engineer", %{})
      assert EE.exempt?("telegram", %{})
      refute EE.exempt?("engineer", %{"delegation_depth" => 1})
      refute EE.exempt?("curiosity_loop", %{})
      refute EE.exempt?(nil, %{})
    end

    test "the channel half is unchanged — this is a narrowing, not a re-classification" do
      for channel <- ["engineer", "telegram", "telegram_operator"] do
        assert EE.interactive?(channel), "#{channel} stopped being interactive"
        assert EE.exempt?(channel, %{}), "#{channel}'s EDGE job stopped being exempt"
      end

      for channel <- ["curiosity_loop", "cron", "mcp", "tasks", nil] do
        refute EE.interactive?(channel)
      end
    end
  end

  describe "descriptor/1" do
    test "lifts exactly the two fields, from either convention" do
      assert EE.descriptor(%{"delegation_depth" => 2, "parent_job" => "j", "goal" => "x"}) ==
               %{delegation_depth: 2, parent_job: "j"}

      assert EE.descriptor(%{delegation_depth: 2, parent_job: "j"}) ==
               %{delegation_depth: 2, parent_job: "j"}

      assert EE.descriptor("not a map") == %{delegation_depth: nil, parent_job: nil}
    end

    test "round-trips a real Delegate sub-job payload to `not edge`" do
      payload = %{
        "goal" => "sub",
        "parent_job" => "job-parent",
        "delegate_actor" => "critic",
        "channel" => "engineer",
        "delegation_depth" => 1
      }

      refute payload |> EE.descriptor() |> EE.edge?()
      refute EE.exempt?("engineer", EE.descriptor(payload))
    end
  end

  describe "the callers actually pass it" do
    test "JobQueue.freeze_attrs/3 carries both depth signals" do
      attrs =
        Crane.JobQueue.freeze_attrs(
          %{"channel" => "engineer", "delegation_depth" => 2, "parent_job" => "job-p"},
          "engineer",
          "corr-1"
        )

      assert attrs.delegation_depth == 2
      assert attrs.parent_job == "job-p"
      refute EE.edge?(attrs)
      bare = Crane.JobQueue.freeze_attrs(nil, "engineer", "corr-1")
      assert Map.has_key?(bare, :delegation_depth)
      assert Map.has_key?(bare, :parent_job)
      assert EE.edge?(bare)
    end

    test "Auditor.Freeze.exempt?/2 exempts the edge job and not its descendants" do
      freeze = %{include_interactive: false, exempt: []}

      edge = Crane.JobQueue.freeze_attrs(%{"channel" => "engineer"}, "engineer", "c")

      child =
        Crane.JobQueue.freeze_attrs(
          %{"channel" => "engineer", "delegation_depth" => 1, "parent_job" => "j"},
          "engineer",
          "c"
        )

      assert Crane.Auditor.Freeze.exempt?(edge, freeze)
      refute Crane.Auditor.Freeze.exempt?(child, freeze)
      assert Crane.Auditor.Freeze.exempt?(edge, %{freeze | include_interactive: true})
      refute Crane.Auditor.Freeze.exempt?(child, %{freeze | include_interactive: true})
      assert Crane.Auditor.Freeze.exempt?(child, %{freeze | exempt: [{:channel, "engineer"}]})
    end
  end
end
