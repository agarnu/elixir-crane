# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EngineerOutboxRoutesTest do
  @moduledoc false
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  @token "test-engineer-outbox-token"

  setup do
    prev_enabled = Application.get_env(:crane, :engineer_channel_enabled)
    prev_tokens = System.get_env("CRANE_ENGINEER_ALLOWED_TOKENS")
    System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", @token)

    on_exit(fn ->
      if prev_enabled,
        do: Application.put_env(:crane, :engineer_channel_enabled, prev_enabled),
        else: Application.delete_env(:crane, :engineer_channel_enabled)

      if prev_tokens,
        do: System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", prev_tokens),
        else: System.delete_env("CRANE_ENGINEER_ALLOWED_TOKENS")
    end)

    :ok
  end

  defp set_enabled(value), do: Application.put_env(:crane, :engineer_channel_enabled, value)

  defp get_outbox(token) do
    conn = conn(:get, "/channel/engineer/outbox")
    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    Crane.Router.call(conn, Crane.Router.init([]))
  end

  defp post_ack(body_map, token) do
    conn =
      conn(:post, "/channel/engineer/outbox/ack", Jason.encode!(body_map))
      |> put_req_header("content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    Crane.Router.call(conn, Crane.Router.init([]))
  end

  test "outbox GET returns 404 when channel is disabled, even with a valid token" do
    set_enabled(false)
    conn = get_outbox(@token)

    assert conn.status == 404
    assert Jason.decode!(conn.resp_body)["error"] == "not found"
  end

  test "outbox ack returns 404 when channel is disabled, even with a valid token" do
    set_enabled(false)
    conn = post_ack(%{"all" => true}, @token)

    assert conn.status == 404
    assert Jason.decode!(conn.resp_body)["error"] == "not found"
  end

  test "outbox GET returns 401 when enabled but no token is presented" do
    set_enabled(true)
    conn = get_outbox(nil)

    assert conn.status == 401
  end

  test "outbox GET returns 401 when enabled but token is not in allowlist" do
    set_enabled(true)
    conn = get_outbox("wrong-token")

    assert conn.status == 401
  end

  test "outbox GET returns pending messages when enabled and authorized" do
    set_enabled(true)
    conn = get_outbox(@token)

    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert is_list(body["messages"])
    assert is_integer(body["count"])
  end
end
