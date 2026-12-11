# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.McpEndpointTest do
  @moduledoc false
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  @token "test-mcp-token-xyz"

  setup do
    prev_enabled = Application.get_env(:crane, :mcp_server_enabled, false)
    prev_tokens = System.get_env("CRANE_MCP_ALLOWED_TOKENS")

    Application.put_env(:crane, :mcp_server_enabled, true)
    System.put_env("CRANE_MCP_ALLOWED_TOKENS", @token)

    on_exit(fn ->
      Application.put_env(:crane, :mcp_server_enabled, prev_enabled)

      if prev_tokens,
        do: System.put_env("CRANE_MCP_ALLOWED_TOKENS", prev_tokens),
        else: System.delete_env("CRANE_MCP_ALLOWED_TOKENS")
    end)

    :ok
  end

  test "404 when the MCP server is disabled (feature flag off)" do
    Application.put_env(:crane, :mcp_server_enabled, false)

    conn = post_mcp(rpc("tools/list"), nil)

    assert conn.status == 404
  end

  test "401 with no bearer token" do
    conn = post_mcp(rpc("tools/list"), nil)

    assert conn.status == 401
  end

  test "401 with a token not in the allowlist" do
    conn = post_mcp(rpc("tools/list"), "wrong-token")

    assert conn.status == 401
  end

  test "tools/list with a valid token returns the allowlisted mcp channel subset" do
    conn = post_mcp(rpc("tools/list"), @token)

    assert conn.status == 200
    %{"result" => %{"tools" => tools}} = Jason.decode!(conn.resp_body)
    names = Enum.map(tools, & &1["name"])

    assert "calculate" in names
    assert "echo" in names
    refute "shell_exec" in names
    refute "file_write" in names
    refute "patch_skill" in names
  end

  test "tools/list result tools carry an MCP-shaped inputSchema" do
    conn = post_mcp(rpc("tools/list"), @token)

    %{"result" => %{"tools" => tools}} = Jason.decode!(conn.resp_body)
    calculate = Enum.find(tools, &(&1["name"] == "calculate"))

    assert %{"type" => "object", "properties" => props, "required" => required} =
             calculate["inputSchema"]

    assert Map.has_key?(props, "expression")
    assert "expression" in required
  end

  test "tools/call on an allowed tool executes via ToolRunner and returns its result" do
    conn =
      post_mcp(
        rpc("tools/call", %{"name" => "calculate", "arguments" => %{"expression" => "1 + 2"}}),
        @token
      )

    assert conn.status == 200

    %{"result" => %{"content" => [%{"type" => "text", "text" => text}]}} =
      Jason.decode!(conn.resp_body)

    assert %{"result" => 3} = Jason.decode!(text)
  end

  test "tools/call on a channel-denied tool is rejected without executing" do
    conn =
      post_mcp(
        rpc("tools/call", %{"name" => "shell_exec", "arguments" => %{"command" => "echo hi"}}),
        @token
      )

    assert conn.status == 200
    %{"result" => result} = Jason.decode!(conn.resp_body)

    assert result["isError"] == true
    assert [%{"type" => "text", "text" => text}] = result["content"]
    assert text =~ "not permitted"
  end

  defp rpc(method, params \\ %{}) do
    Jason.encode!(%{"jsonrpc" => "2.0", "id" => 1, "method" => method, "params" => params})
  end

  defp post_mcp(body, token) do
    conn =
      conn(:post, "/mcp", body)
      |> put_req_header("content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn

    Crane.Router.call(conn, Crane.Router.init([]))
  end
end
