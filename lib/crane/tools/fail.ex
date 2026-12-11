# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Fail do
  @moduledoc """
  Fault-injection fixture tool that always fails, for exercising error handling in the tool
  layer. It implements the tool behaviour, declaring a test_fixture reach in its manifest, and
  advertises itself under the name fail with a failure-simulation capability. Its single
  optional reason parameter sets the error message and defaults to intentional failure.
  Execution never succeeds: it returns an execution error tuple carrying that reason.

  - manifest/0 declares the tool's reach as test_fixture.
  - describe/0 returns the name, capabilities, description, and params.
  - execute/1 returns {:error, :execution, reason}, using the reason parameter or the default.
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
      name: "fail",
      capabilities: ["failure-simulation"],
      description: "Always fails. For testing error handling.",
      params: [
        %{
          name: "reason",
          type: "string",
          required: false,
          description: "failure reason message",
          default: "intentional failure"
        }
      ]
    }
  end

  @impl true
  def execute(params) do
    {:error, :execution, Map.get(params, "reason", "intentional failure")}
  end
end
