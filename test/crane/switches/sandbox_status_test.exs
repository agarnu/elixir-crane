# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Switches.SandboxStatusTest do
  use ExUnit.Case, async: false
  import Plug.Test

  @opts Crane.Router.init([])

  setup do
    saved = Application.fetch_env(:crane, :sandbox_require_fence)

    on_exit(fn ->
      case saved do
        {:ok, v} -> Application.put_env(:crane, :sandbox_require_fence, v)
        :error -> Application.delete_env(:crane, :sandbox_require_fence)
      end
    end)

    :ok
  end

  test "the fence is required unless explicitly switched off" do
    Application.delete_env(:crane, :sandbox_require_fence)
    assert Crane.Sandbox.require_fence?()
    Application.put_env(:crane, :sandbox_require_fence, false)
    refute Crane.Sandbox.require_fence?()
  end

  test "state: fenced, unfenced (opted in) or unavailable (refused or no runner)" do
    assert Crane.Sandbox.state(true, true) == "fenced"
    assert Crane.Sandbox.state(true, false) == "fenced"
    assert Crane.Sandbox.state(false, true) == "unavailable"
    assert Crane.Sandbox.state(false, false) == "unfenced"
    assert Crane.Sandbox.state(:no_runner, false) == "unavailable"

    status = Crane.Sandbox.status(probe: {false, "landlock unavailable"}, require_fence: false)
    assert status.state == "unfenced"
    assert status.detail == "landlock unavailable"
  end

  test "GET /health carries the sandbox state" do
    conn = Crane.Router.call(conn(:get, "/health"), @opts)
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert %{"state" => state, "require_fence" => _, "code_act_enabled" => _} = body["sandbox"]
    assert state in ["fenced", "unfenced", "unavailable"]
    assert is_boolean(body["persistence"]["ok"])
    assert is_list(body["persistence"]["not_persistent"])
  end
end
