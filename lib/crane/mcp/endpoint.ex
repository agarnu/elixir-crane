# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mcp.Endpoint do
  @moduledoc """
  This module is the HTTP entry point for the MCP server, exposed as a Plug. It is off unless
  the mcp_server_enabled application setting is true, in which case requests get a 404. Each
  request must carry a Bearer token in its authorization header. The token is checked against
  the sender allowlist for the mcp channel, and failures receive a 401. Allowed requests are
  logged and handed to the MCP HTTP plug, while denials are logged with only whether a token
  was present.
  - init/1 builds the MCP HTTP plug options with SSE enabled and CORS and OAuth disabled.
  - call/2 applies the enabled check, then the token check, before delegating.
  - The mcp_server_enabled key defaults to false.
  - Allowed-request audit entries record the request path and method.
  """
  @behaviour Plug
  import Plug.Conn
  require Logger

  alias Crane.{Audit, SenderAllowlist}

  @channel "mcp"

  @impl true
  def init(_opts) do
    ExMCP.HttpPlug.init(
      handler: Crane.Mcp.Handler,
      server_info: %{name: "crane", version: "0.1.0"},
      sse_enabled: true,
      cors_enabled: false,
      oauth_enabled: false
    )
  end

  @impl true
  def call(conn, exmcp_opts) do
    if enabled?() do
      authorize(conn, exmcp_opts)
    else
      send_json(conn, 404, %{error: "not found"})
    end
  end

  defp authorize(conn, exmcp_opts) do
    case bearer_token(conn) do
      nil ->
        deny(conn, false)

      token ->
        if SenderAllowlist.allowed?(@channel, token) do
          Audit.log(@channel, "request_allowed", %{path: conn.request_path, method: conn.method})
          ExMCP.HttpPlug.call(conn, exmcp_opts)
        else
          deny(conn, true)
        end
    end
  end

  defp deny(conn, token_present?) do
    Audit.log(@channel, "request_denied", %{token_present: token_present?})
    send_json(conn, 401, %{error: "unauthorized"})
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> token] -> String.trim(token)
      _ -> nil
    end
  end

  defp send_json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
    |> halt()
  end

  defp enabled?, do: Application.get_env(:crane, :mcp_server_enabled, false)
end
