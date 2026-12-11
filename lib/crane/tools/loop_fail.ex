# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.LoopFail do
  @moduledoc """
  A test fixture tool that always fails with a loop-halt error, for exercising halt behavior.
  It implements the tool behaviour and declares its manifest with a test_fixture reach.
  Calling it performs no work: execute/1 returns a loop error tuple whose reason is the
  optional reason parameter, or a default message when none is given.
  - manifest/0 declares the tool's reach as test_fixture.
  - describe/0 exposes the name loop_fail, its loop-failure-simulation capability, and the
    optional string parameter reason.
  - execute/1 returns {:error, :loop, reason}.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:test_fixture],
      note: "fault-injection fixture; see sleep"
    )
  end

  @impl true
  def describe do
    %{
      name: "loop_fail",
      capabilities: ["loop-failure-simulation"],
      description: "Always triggers a loop-halt failure. For testing halt behavior.",
      params: [
        %{
          name: "reason",
          type: "string",
          required: false,
          description: "failure reason",
          default: "simulated control-loop failure"
        }
      ]
    }
  end

  @impl true
  def execute(params) do
    reason = Map.get(params, "reason", "simulated control-loop failure")
    {:error, :loop, reason}
  end
end
