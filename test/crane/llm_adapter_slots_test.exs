# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LlmAdapterSlotsTest do
  @moduledoc false
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Crane.LlmAdapter

  @multimodal_501 ~s({"error":{"code":501,"message":"This feature is not supported by multimodal","type":"not_supported_error"}})
  @other_501 ~s({"error":{"code":501,"message":"slot state file missing","type":"server_error"}})
  defmodule Stub do
    @behaviour Plug

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, agent: agent) do
      {status, body} =
        Agent.get_and_update(agent, fn %{count: n, responses: [r | rest]} = s ->
          responses = if rest == [], do: [r], else: rest
          {r, %{s | count: n + 1, responses: responses}}
        end)

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, body)
    end
  end

  defp start_stub(responses) do
    {:ok, agent} = Agent.start_link(fn -> %{count: 0, responses: responses} end)
    port = 21_000 + rem(System.unique_integer([:positive]), 8_000)

    {:ok, _server} =
      start_supervised(
        {Bandit, plug: {Stub, agent: agent}, ip: :loopback, port: port, startup_log: false},
        id: {:stub, port}
      )

    {port, agent}
  end

  defp request_count(agent), do: Agent.get(agent, & &1.count)

  setup do
    LlmAdapter.reset_slots_unsupported()
    on_exit(fn -> LlmAdapter.reset_slots_unsupported() end)
    :ok
  end

  test "multimodal 501 is detected once, then short-circuits with zero HTTP" do
    {port, agent} = start_stub([{501, @multimodal_501}])
    opts = %{host: "127.0.0.1", port: port}

    log =
      capture_log(fn ->
        assert {:error, :slots_unsupported} = LlmAdapter.slot_restore(0, opts)
        assert request_count(agent) == 1
        assert {:error, :slots_unsupported} = LlmAdapter.slot_restore(0, opts)
        assert {:error, :slots_unsupported} = LlmAdapter.slot_save(0, opts)
        assert {:error, :slots_unsupported} = LlmAdapter.slot_save(3, opts)
        assert request_count(agent) == 1
      end)

    assert log =~ "does not support slot save/restore"
    refute log =~ "slot restore failed"
    refute log =~ "slot save failed"
    assert length(String.split(log, "does not support slot save/restore")) == 2
  end

  test "a DIFFERENT 501 is a real error: surfaced, not cached, retried over HTTP" do
    {port, agent} = start_stub([{501, @other_501}])
    opts = %{host: "127.0.0.1", port: port}

    log =
      capture_log(fn ->
        assert {:error, {:http, 501, _, body}} = LlmAdapter.slot_save(0, opts)
        assert body =~ "server_error"
        assert {:error, {:http, 501, _, _}} = LlmAdapter.slot_save(0, opts)
        assert request_count(agent) == 2
      end)

    assert log =~ "slot save failed"
    refute log =~ "does not support slot save/restore"
  end

  test "a 501 with an undecodable body is not swallowed either" do
    {port, agent} = start_stub([{501, "Not Implemented"}])
    opts = %{host: "127.0.0.1", port: port}

    capture_log(fn ->
      assert {:error, {:http, 501, _, "Not Implemented"}} = LlmAdapter.slot_restore(0, opts)
      assert {:error, {:http, 501, _, _}} = LlmAdapter.slot_restore(0, opts)
      assert request_count(agent) == 2
    end)
  end

  test "successful save/restore stays :ok and is never cached as unsupported" do
    {port, agent} = start_stub([{200, ~s({"success":true})}])
    opts = %{host: "127.0.0.1", port: port}

    capture_log(fn ->
      assert :ok = LlmAdapter.slot_save(0, opts)
      assert :ok = LlmAdapter.slot_restore(0, opts)
      assert request_count(agent) == 2
    end)
  end

  test "the unsupported cache is per-server: another host:port is unaffected" do
    {port_a, agent_a} = start_stub([{501, @multimodal_501}])
    {port_b, agent_b} = start_stub([{200, ~s({"success":true})}])

    capture_log(fn ->
      assert {:error, :slots_unsupported} =
               LlmAdapter.slot_save(0, %{host: "127.0.0.1", port: port_a})

      assert :ok = LlmAdapter.slot_save(0, %{host: "127.0.0.1", port: port_b})
      assert request_count(agent_a) == 1
      assert request_count(agent_b) == 1
    end)
  end
end
