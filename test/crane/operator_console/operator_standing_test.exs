# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.OperatorConsole.OperatorStandingTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Crane.Governance.PipelineServer

  @op "test-operator-standing-token"
  @eng "test-engineer-standing-token"
  @vars ~w(CRANE_OPERATOR_ALLOWED_TOKENS CRANE_OPERATOR_ALLOWED_TOKEN_SHA256
           CRANE_ENGINEER_ALLOWED_TOKENS CRANE_TASKS_ALLOWED_TOKENS)

  setup do
    saved = for v <- @vars, do: {v, System.get_env(v)}
    System.put_env("CRANE_OPERATOR_ALLOWED_TOKENS", @op)
    System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", @eng)
    System.put_env("CRANE_TASKS_ALLOWED_TOKENS", "operator:" <> @op)
    System.delete_env("CRANE_OPERATOR_ALLOWED_TOKEN_SHA256")

    on_exit(fn ->
      for {v, val} <- saved, do: if(val, do: System.put_env(v, val), else: System.delete_env(v))
    end)

    :ok
  end

  defp call(method, path, body, token) do
    conn =
      conn(method, path, Jason.encode!(body || %{}))
      |> put_req_header("content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    conn = Crane.Router.call(conn, Crane.Router.init([]))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  describe "the operator's own job channel" do
    test "a tool that needs file access is refused on tasks and admitted on operator" do
      assert %{static: {:deny, _}} = Crane.Permissions.explain("tasks", "file_read")
      assert %{static: {:allow, _}} = Crane.Permissions.explain("operator", "file_read")
    end

    test "POST /operator/tasks refuses no token and the engineer's token" do
      body = %{"goal" => "read a file"}
      assert {401, _} = call(:post, "/operator/tasks", body, nil)
      assert {401, _} = call(:post, "/operator/tasks", body, @eng)
      assert {401, _} = call(:post, "/operator/tasks", body, "wrong")
    end

    test "POST /channel/operator/message refuses no token and the engineer's token" do
      assert {401, _} = call(:post, "/channel/operator/message", %{"text" => "hi"}, nil)
      assert {401, _} = call(:post, "/channel/operator/message", %{"text" => "hi"}, @eng)
    end

    test "control: POST /operator/tasks with the operator token enqueues a job on channel operator" do
      assert {400, _} = call(:post, "/operator/tasks", %{"goal" => " "}, @op)

      {201, body} =
        call(:post, "/operator/tasks", %{"goal" => "standing probe", "max_steps" => 1}, @op)

      assert %{"ok" => true, "job_id" => job_id, "blackboard_id" => item_id} = body
      assert is_binary(job_id)
      assert %{"channel" => "operator", "submitter" => "operator"} = Crane.AddressBoard.get(item_id)
    end

    test "/tasks keeps working with the labelled operator token" do
      assert {400, _} = call(:post, "/tasks", %{"goal" => ""}, @op)
      assert {401, _} = call(:post, "/tasks", %{"goal" => "x"}, @eng)
    end
  end

  describe "governance writes over HTTP" do
    defp seated_on(arbiter) do
      {:ok, p} =
        PipelineServer.propose(
          PipelineServer,
          :plan_decompose,
          %{"goal" => "standing test", "initiative_id" => "init-standing-test"},
          "orchestrator:decompose",
          threshold: {:quorum, %{rule: :simple_majority, required: 1}},
          scope: %{descriptor: %{"arbiter" => arbiter}, member?: fn a -> a == arbiter end}
        )

      p
    end

    test "the operator token casts a position as the operator" do
      p = seated_on("operator")

      {200, body} =
        call(:post, "/governance/pipelines/#{p.id}/position", %{"stance" => "dissent"}, @op)

      assert body["actor"] == "operator"
      assert PipelineServer.get(p.id).status == :rejected
    end

    test "the engineer token cannot cast the operator's position, even naming the operator" do
      p = seated_on("operator")

      {status, body} =
        call(
          :post,
          "/governance/pipelines/#{p.id}/position",
          %{"stance" => "assent", "actor" => "operator"},
          @eng
        )

      assert status == 400
      assert body["ok"] == false
      assert PipelineServer.get(p.id).status == :open
    end

    test "control: the engineer token still casts its own position" do
      p = seated_on("engineer")

      {200, body} =
        call(:post, "/governance/pipelines/#{p.id}/position", %{"stance" => "dissent"}, @eng)

      assert body["actor"] == "engineer"
    end

    test "no token and a wrong token are refused" do
      p = seated_on("operator")
      path = "/governance/pipelines/#{p.id}/position"
      assert {401, _} = call(:post, path, %{"stance" => "assent"}, nil)
      assert {403, _} = call(:post, path, %{"stance" => "assent"}, "wrong")
    end
  end

  describe "hashed operator token" do
    test "the operator is admitted by the sha256 of its token alone" do
      System.delete_env("CRANE_OPERATOR_ALLOWED_TOKENS")
      hash = :crypto.hash(:sha256, @op) |> Base.encode16(case: :lower)
      System.put_env("CRANE_OPERATOR_ALLOWED_TOKEN_SHA256", hash)
      assert {200, _} = call(:get, "/operator/pending", nil, @op)
      assert {401, _} = call(:get, "/operator/pending", nil, @eng)
    end

    test "control: a hash of another token admits nobody" do
      System.delete_env("CRANE_OPERATOR_ALLOWED_TOKENS")
      hash = :crypto.hash(:sha256, "other") |> Base.encode16(case: :lower)
      System.put_env("CRANE_OPERATOR_ALLOWED_TOKEN_SHA256", hash)
      assert {401, _} = call(:get, "/operator/pending", nil, @op)
    end
  end
end
