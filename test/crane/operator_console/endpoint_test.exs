# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.OperatorConsole.EndpointTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Crane.Permissions.ChannelPolicy

  @op "test-operator-endpoint-token"
  @eng "test-engineer-endpoint-token"

  setup do
    saved =
      for v <- ~w(CRANE_OPERATOR_ALLOWED_TOKENS CRANE_ENGINEER_ALLOWED_TOKENS),
          do: {v, System.get_env(v)}

    System.put_env("CRANE_OPERATOR_ALLOWED_TOKENS", @op)
    System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", @eng)

    on_exit(fn ->
      for {v, val} <- saved, do: if(val, do: System.put_env(v, val), else: System.delete_env(v))
    end)

    :ok
  end

  defp post(body, token) do
    conn =
      conn(:post, "/channel/operator/message", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    Crane.Router.call(conn, Crane.Router.init([])).status
  end

  test "the message route refuses no token, a wrong token and the engineer's token" do
    assert post(%{"text" => ""}, nil) == 401
    assert post(%{"text" => ""}, "wrong") == 401
    assert post(%{"text" => ""}, @eng) == 401
  end

  test "control: the operator token reaches request validation" do
    assert post(%{"text" => "  "}, @op) == 400
  end

  test "the operator console has the chat profile's standing, and may hold mandates" do
    console = ChannelPolicy.profile("operator")
    chat = ChannelPolicy.profile("telegram_operator")
    assert Map.delete(console, :mandates) == Map.delete(chat, :mandates)
    assert console.mandates == true
    assert chat.mandates == false
    assert Crane.Mandate.Standing.operator_trust?(ChannelPolicy.profile("operator"))
    assert Crane.Governance.Protected.channel?("operator")
  end
end
