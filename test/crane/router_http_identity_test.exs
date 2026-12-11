# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.RouterHttpIdentityTest do
  @moduledoc false
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias Crane.Plugs.NetworkOrigin

  @opts Crane.Router.init([])
  @loopback {127, 0, 0, 1}

  setup do
    NetworkOrigin.reset_cache()
    on_exit(fn -> NetworkOrigin.reset_cache() end)
    :ok
  end

  defp post(path, body) do
    :post
    |> conn(path, Jason.encode!(body))
    |> put_req_header("content-type", "application/json")
    |> Map.put(:remote_ip, @loopback)
    |> Crane.Router.call(@opts)
  end

  test "POST /tools/call from a trusted origin is gated as the http channel, not as internal" do
    conn = post("/tools/call", %{tool: "file_read", params: %{path: "/etc/hostname"}})

    assert conn.status == 400
    body = Jason.decode!(conn.resp_body)
    assert body["ok"] == false
    assert body["error"] =~ "channel 'http'"
    refute conn.resp_body =~ ~r/[a-f0-9]{8}/, "hostname-like content leaked"
  end

  test "positive control: an :open tool still runs over the same route" do
    conn = post("/tools/call", %{tool: "echo", params: %{message: "identity-check"}})
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body)["ok"] == true
    assert conn.resp_body =~ "identity-check"
  end

  test "the http profile is characterized as external free text: :open, no mandates, no send_media" do
    assert {:gated, %{ceiling: :open, mandates: false}} =
             Crane.Permissions.ChannelPolicy.standing("http")

    assert {:ok, tools} = Crane.Permissions.allowed_tools("http")
    assert "echo" in tools
    refute "file_read" in tools
    refute "send_media" in tools
    assert "http" in Crane.Permissions.gated_channels()
  end

  test "POST /jobs still enqueues, and a body-supplied channel does not survive" do
    assert Crane.Router.stamp_http_identity(%{"channel" => "engineer", "goal" => "x"}) ==
             %{"channel" => "http", "goal" => "x"}

    assert Crane.Router.stamp_http_identity(%{}) == %{"channel" => "http"}

    conn = post("/jobs", %{type: "echo", payload: %{"channel" => "engineer"}})
    assert conn.status == 201
    assert Jason.decode!(conn.resp_body)["ok"] == true
  end

  test "POST /jobs with no max_steps gets the queue's own default, and a given one is kept" do
    conn = post("/jobs", %{type: "echo"})
    assert conn.status == 201
    job_id = Jason.decode!(conn.resp_body)["job_id"]
    assert %{max: 60} = Crane.StepBudget.status(job_id)
    assert Crane.JobQueue.default_max_steps() == 60
    conn = post("/jobs", %{type: "echo", max_steps: 7})
    assert conn.status == 201
    assert %{max: 7} = Crane.StepBudget.status(Jason.decode!(conn.resp_body)["job_id"])
  end
end
