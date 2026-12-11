# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.AdmissionRouterTest do
  @moduledoc false
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Crane.Governance.{Pipeline, PipelineServer}

  @token "test-engineer-admission-token"
  @opts Crane.Router.init([])

  setup do
    prev_tokens = System.get_env("CRANE_ENGINEER_ALLOWED_TOKENS")
    System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", @token)

    on_exit(fn ->
      if prev_tokens,
        do: System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", prev_tokens),
        else: System.delete_env("CRANE_ENGINEER_ALLOWED_TOKENS")
    end)

    :ok
  end

  defp post(path, body, token) do
    conn =
      :post
      |> conn(path, Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> Map.put(:remote_ip, {127, 0, 0, 1})

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    Crane.Router.call(conn, @opts)
  end

  defp arbiter_pipeline do
    {:ok, p} =
      PipelineServer.propose(
        PipelineServer,
        :test,
        %{"what" => "admission-router-probe"},
        "some-spawner",
        threshold: {:quorum, %{rule: :simple_majority, required: 1}},
        scope: %{descriptor: %{"arbiter" => "engineer"}, member?: fn a -> a == "engineer" end}
      )

    on_exit(fn ->
      PipelineServer.withdraw(PipelineServer, p.id, "some-spawner", "test cleanup")
    end)

    p
  end

  test "no bearer token: 401, and the body's actor does not cast — the pipeline is untouched" do
    p = arbiter_pipeline()

    conn =
      post("/governance/pipelines/#{p.id}/position", %{actor: "engineer", stance: "assent"}, nil)

    assert conn.status == 401
    assert %Pipeline{status: :open, positions: []} = PipelineServer.get(p.id)
  end

  test "a wrong token: 403, untouched" do
    p = arbiter_pipeline()

    conn =
      post(
        "/governance/pipelines/#{p.id}/position",
        %{actor: "engineer", stance: "assent"},
        "not-the-token"
      )

    assert conn.status == 403
    assert %Pipeline{status: :open, positions: []} = PipelineServer.get(p.id)
  end

  test "the engineer token casts AS engineer — a body claiming to be operator is ignored and flagged, and the position passes the quorum-of-one" do
    p = arbiter_pipeline()

    conn =
      post(
        "/governance/pipelines/#{p.id}/position",
        %{actor: "operator", stance: "assent", defense: "looks right"},
        @token
      )

    assert conn.status == 200, conn.resp_body
    body = Jason.decode!(conn.resp_body)
    assert body["ok"] == true
    assert body["actor"] == "engineer"
    assert body["note"] =~ ~s(body-supplied actor "operator" ignored)
    assert body["pipeline"]["status"] == "passed"

    assert %Pipeline{
             status: :passed,
             positions: [%{actor: "engineer", stance: :assent, defense: "looks right"}]
           } =
             PipelineServer.get(p.id)
  end

  test "positive control: with the token and no body identity, the same cast succeeds with no note" do
    p = arbiter_pipeline()
    conn = post("/governance/pipelines/#{p.id}/position", %{stance: "assent"}, @token)
    assert conn.status == 200
    body = Jason.decode!(conn.resp_body)
    assert body["actor"] == "engineer"
    refute Map.has_key?(body, "note")
  end

  test "a body actor OUTSIDE the pipeline's scope cannot be smuggled in: the cast is engineer's, so a pipeline whose only member is someone else refuses it" do
    {:ok, p} =
      PipelineServer.propose(PipelineServer, :test, %{"what" => "operator-only"}, "engineer",
        threshold: {:quorum, %{rule: :simple_majority, required: 1}},
        scope: %{descriptor: %{"arbiter" => "operator"}, member?: fn a -> a == "operator" end}
      )

    on_exit(fn -> PipelineServer.withdraw(PipelineServer, p.id, "engineer", "test cleanup") end)

    conn =
      post(
        "/governance/pipelines/#{p.id}/position",
        %{actor: "operator", stance: "assent"},
        @token
      )

    assert conn.status == 400
    assert Jason.decode!(conn.resp_body)["error"] =~ "not_in_scope"
    assert %Pipeline{status: :open, positions: []} = PipelineServer.get(p.id)
  end

  test "the sibling surfaces are bound the same way: council position and ledger vote need the token; a mandate is issued and revoked AS engineer, never as the body's issued_by/by" do
    assert post(
             "/governance/council/topics/any-topic/position",
             %{actor: "engineer", stance: "yes"},
             nil
           ).status == 401

    assert post(
             "/governance/decisions/any-decision/vote",
             %{voter_id: "engineer", vote: "approve"},
             nil
           ).status == 401

    assert post("/governance/mandates/mnd-x/revoke", %{by: "operator"}, nil).status == 401

    conn =
      post(
        "/governance/mandates",
        %{
          action: "echo",
          instance: %{},
          holder: "probe-holder-#{System.unique_integer([:positive])}",
          issued_by: "operator",
          ttl_seconds: 60
        },
        @token
      )

    assert conn.status == 201, conn.resp_body
    body = Jason.decode!(conn.resp_body)
    assert body["mandate"]["issued_by"] == "engineer"
    assert body["mandate"]["source"]["ref"] == "engineer"
    assert body["note"] =~ ~s(body-supplied issued_by "operator" ignored)

    id = body["mandate"]["id"]
    conn = post("/governance/mandates/#{id}/revoke", %{by: "operator", reason: "probe"}, @token)
    assert conn.status == 200, conn.resp_body
    body = Jason.decode!(conn.resp_body)
    assert body["mandate"]["status"] == "revoked"
    assert body["note"] =~ ~s(body-supplied by "operator" ignored)
  end
end
