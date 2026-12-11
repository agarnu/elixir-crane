# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mcp.Handler do
  @moduledoc """
  Serves the crane tool set to external clients over the Model Context Protocol. It answers
  the initialize handshake, lists tools from the expertise directory with their parameters
  mapped to JSON schema types, and executes tool calls through the tool runner. Tools denied
  for the MCP channel are hidden from listings and refused when called. Each call is
  registered as its own job in the context buffer before it runs, and results are returned as
  text content, with non-string values JSON-encoded.
  - handle_initialize/2 reports the protocol version, server name, and tools capability.
  - handle_list_tools/2 lists the tools not denied for the channel.
  - handle_call_tool/3 checks the channel gate, runs the tool, and returns the result or an
    error flagged isError.
  """
  use ExMCP.Server.Handler

  alias Crane.{ContextBuffer, ExpertiseDirectoryServer, ToolRunner}

  @channel "mcp"

  @impl true
  def handle_initialize(_params, state) do
    {:ok,
     %{
       protocolVersion: "2025-11-25",
       serverInfo: %{name: "crane", version: "0.1.0"},
       capabilities: %{tools: %{}}
     }, state}
  end

  @impl true
  def handle_list_tools(_cursor, state) do
    tools =
      ExpertiseDirectoryServer.describe_all_tools()
      |> Enum.reject(fn %{name: name} ->
        ExpertiseDirectoryServer.channel_denied?(@channel, name)
      end)
      |> Enum.map(&to_mcp_tool/1)

    {:ok, tools, nil, state}
  end

  @impl true
  def handle_call_tool(name, arguments, state) do
    if ExpertiseDirectoryServer.channel_denied?(@channel, name) do
      {:ok, tool_error("tool '#{name}' not permitted for channel '#{@channel}'"), state}
    else
      job_id = "mcp-#{:erlang.unique_integer([:positive, :monotonic])}"

      ContextBuffer.register_job(job_id, %{
        channel: @channel,
        goal: "mcp tools/call #{name}",
        root_goal: "mcp tools/call #{name}"
      })

      case ToolRunner.call(job_id, name, arguments, channel: @channel) do
        {:ok, value} ->
          {:ok, tool_success(render(value)), state}

        {:error, failure_class, reason} ->
          {:ok, tool_error("#{failure_class}: #{render(reason)}"), state}
      end
    end
  end

  defp to_mcp_tool(%{name: name, description: description, params: params}) do
    %{
      name: name,
      description: description,
      inputSchema: %{
        type: "object",
        properties: Map.new(params, &param_schema/1),
        required: params |> Enum.filter(& &1.required) |> Enum.map(& &1.name)
      }
    }
  end

  defp param_schema(%{name: name, type: type, description: description}) do
    {name, %{type: json_type(type), description: description}}
  end

  defp json_type("integer"), do: "integer"
  defp json_type("number"), do: "number"
  defp json_type("boolean"), do: "boolean"
  defp json_type(_), do: "string"

  defp tool_success(text), do: [%{type: "text", text: text}]
  defp tool_error(text), do: %{content: [%{type: "text", text: text}], isError: true}

  defp render(value) when is_binary(value), do: value

  defp render(value) do
    case Jason.encode(value) do
      {:ok, json} -> json
      {:error, _} -> inspect(value)
    end
  end
end
