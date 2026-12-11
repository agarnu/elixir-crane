# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Sleep do
  @moduledoc """
  Tool implementation for a sleep operation, declared as a fault-injection test fixture. It
  implements the Crane.Tool behaviour. Its manifest sets reach to test_fixture and carries a
  note that the tool is never auto-granted because it has no caller-facing value. Its
  description exposes one required integer parameter, ms, with the capabilities delay and
  timing. Execution blocks the calling process for that many milliseconds and returns a
  success message, while a missing or invalid ms value returns a schema error.
  - manifest/0 declares reach and grant policy
  - describe/0 returns the tool name, capabilities, and parameter schema
  - execute/1 sleeps for ms milliseconds (integer, zero or greater)
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:test_fixture],
      note:
        "fault-injection fixture: harmless, but no caller-facing value, so it is never auto-granted (every static grant costs prompt budget)"
    )
  end

  @impl true
  def describe do
    %{
      name: "sleep",
      capabilities: ["delay", "timing"],
      description: "Sleeps for the specified number of milliseconds.",
      params: [
        %{
          name: "ms",
          type: "integer",
          required: true,
          description: "milliseconds to sleep",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"ms" => ms}) when is_integer(ms) and ms >= 0 do
    :timer.sleep(ms)
    {:ok, "slept #{ms}ms"}
  end

  def execute(_), do: {:error, :schema, "missing or invalid 'ms' param (integer ≥ 0)"}
end
