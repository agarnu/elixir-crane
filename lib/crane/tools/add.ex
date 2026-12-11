# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Add do
  @moduledoc """
  Tool implementation that adds two numbers, named "add". It implements the Crane.Tool
  behaviour and exposes its metadata through describe/0. The manifest declares its reach as
  pure, meaning it has no side effects. Its inputs are the numeric params a and b, and any
  other input returns a schema error.
  - manifest/0 declares reach: [:pure]
  - describe/0 returns the name, capabilities, description, and the a and b params
  - execute/1 returns {:ok, a + b} when both a and b are numbers
  - execute/1 returns {:error, :schema, message} for any other input
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:pure])
  end

  @impl true
  def describe do
    %{
      name: "add",
      capabilities: ["addition", "arithmetic"],
      description: "Adds two numbers.",
      params: [
        %{name: "a", type: "number", required: true, description: "first number", default: nil},
        %{name: "b", type: "number", required: true, description: "second number", default: nil}
      ]
    }
  end

  @impl true
  def execute(%{"a" => a, "b" => b}) when is_number(a) and is_number(b) do
    {:ok, a + b}
  end

  def execute(_), do: {:error, :schema, "missing or invalid 'a' and 'b' params (numbers)"}
end
