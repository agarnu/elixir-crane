# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Flaky do
  @moduledoc """
  Test fixture tool that simulates intermittent failure so retry handling can be exercised.
  Each job id gets its own call counter, kept in the calling process dictionary. The first
  fail_times calls return an execution error, and later calls succeed.
  - describe/0 registers the tool as 'flaky' with an integer fail_times parameter (default 1).
  - execute/1 requires the '__job_id__' key, which ToolRunner injects. Without it, a schema
    error is returned.
  - manifest/0 declares the reach as :test_fixture.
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
      name: "flaky",
      capabilities: ["intermittent-failure-simulation"],
      description: "Fails on the first N calls, then succeeds. For testing retry logic.",
      params: [
        %{
          name: "fail_times",
          type: "integer",
          required: false,
          description: "number of times to fail before succeeding",
          default: 1
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id} = params) do
    fail_times = Map.get(params, "fail_times", 1)
    key = {__MODULE__, job_id}
    count = Process.get(key, 0)
    Process.put(key, count + 1)

    if count < fail_times do
      {:error, :execution, "flaky failure #{count + 1}/#{fail_times}"}
    else
      {:ok, "succeeded after #{fail_times} failure(s)"}
    end
  end

  def execute(_), do: {:error, :schema, "missing '__job_id__' param (injected by ToolRunner)"}
end
