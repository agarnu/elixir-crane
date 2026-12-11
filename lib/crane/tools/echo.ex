# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Echo do
  @moduledoc """
  Implements the echo tool, a pure tool that returns its params unchanged so callers can
  confirm the tool call path is working. It declares the capability tags "echo" and
  "call-path-validation" and one optional string parameter, msg. Its manifest sets reach to
  pure, and it holds no state and performs no side effects.
  - manifest/0 declares reach as [:pure].
  - describe/0 returns the tool name, capabilities, description, and the msg parameter.
  - execute/1 returns {:ok, params} with the params unchanged.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:pure])
  end

  @impl true
  def describe do
    %{
      name: "echo",
      capabilities: ["echo", "call-path-validation"],
      description: "Returns params unchanged. Validates the call path is working.",
      params: [
        %{
          name: "msg",
          type: "string",
          required: false,
          description: "message to echo",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params), do: {:ok, params}
end
