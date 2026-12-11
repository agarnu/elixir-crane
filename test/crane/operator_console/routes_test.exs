# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.OperatorConsole.RoutesTest do
  use ExUnit.Case, async: false

  import Plug.Test
  import Plug.Conn

  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Mandate.OperatorSignoff

  @op "test-operator-console-token"
  @eng "test-engineer-console-token"

  setup do
    saved =
      for v <- ~w(CRANE_OPERATOR_ALLOWED_TOKENS CRANE_ENGINEER_ALLOWED_TOKENS),
          do: {v, System.get_env(v)}

    prev = Application.fetch_env(:crane, :engineer_channel_enabled)
    System.put_env("CRANE_OPERATOR_ALLOWED_TOKENS", @op)
    System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", @eng)
    Application.put_env(:crane, :engineer_channel_enabled, true)

    on_exit(fn ->
      for {v, val} <- saved, do: if(val, do: System.put_env(v, val), else: System.delete_env(v))

      case prev do
        {:ok, v} -> Application.put_env(:crane, :engineer_channel_enabled, v)
        :error -> Application.delete_env(:crane, :engineer_channel_enabled)
      end
    end)

    :ok
  end

  defp call(method, path, body, token, headers \\ []) do
    conn =
      if body,
        do: conn(method, path, Jason.encode!(body)) |> put_req_header("content-type", "application/json"),
        else: conn(method, path)

    conn = if token, do: put_req_header(conn, "authorization", "Bearer #{token}"), else: conn
    conn = Enum.reduce(headers, conn, fn {k, v}, c -> put_req_header(c, k, v) end)
    conn = Crane.Router.call(conn, Crane.Router.init([]))
    {conn.status, Jason.decode!(conn.resp_body)}
  end

  @routes [
    {:get, "/channel/operator/outbox", nil},
    {:post, "/channel/operator/outbox/ack", %{"all" => true}},
    {:get, "/operator/pending", nil},
    {:post, "/operator/decisions", %{"ref" => "pipe-mandate-none", "stance" => "assent"}}
  ]

  test "every operator route refuses no token, a wrong token and the engineer's token" do
    for {m, path, body} <- @routes do
      assert {401, _} = call(m, path, body, nil), "#{path} without a token"
      assert {401, _} = call(m, path, body, "wrong"), "#{path} with a wrong token"
      assert {401, _} = call(m, path, body, @eng), "#{path} with the engineer token"
    end
  end

  test "control: the operator token is admitted on every operator route" do
    for {m, path, body} <- @routes do
      {status, _} = call(m, path, body, @op)
      refute status in [401, 403], "#{path} refused the operator token (#{status})"
    end
  end

  test "a gateway principal header naming someone else is refused" do
    assert {403, _} =
             call(:get, "/operator/pending", nil, @op, [{"x-crane-principal", "engineer"}])

    assert {200, _} =
             call(:get, "/operator/pending", nil, @op, [{"x-crane-principal", "operator"}])
  end

  test "a token configured for both principals is refused on the operator routes" do
    System.put_env("CRANE_ENGINEER_ALLOWED_TOKENS", @eng <> "," <> @op)
    assert {401, _} = call(:get, "/operator/pending", nil, @op)
  end

  test "unset operator tokens admit nobody" do
    System.delete_env("CRANE_OPERATOR_ALLOWED_TOKENS")
    assert {401, _} = call(:get, "/operator/pending", nil, @op)
    System.put_env("CRANE_OPERATOR_ALLOWED_TOKENS", "")
    assert {401, _} = call(:get, "/operator/pending", nil, "")
  end

  test "outbox read and ack over HTTP" do
    marker = "console-#{System.unique_integer([:positive])}"
    :ok = Crane.Attention.blocked(%{question: marker, to: "operator"})

    {200, body} = call(:get, "/channel/operator/outbox", nil, @op)
    assert [msg] = Enum.filter(body["messages"], &String.contains?(&1["text"], marker))
    assert body["count"] == length(body["messages"])

    {200, pending} = call(:get, "/operator/pending", nil, @op)
    assert Enum.any?(pending["outbox"], &(&1["id"] == msg["id"]))

    assert {200, %{"ok" => true}} =
             call(:post, "/channel/operator/outbox/ack", %{"id" => msg["id"]}, @op)

    {200, after_ack} = call(:get, "/channel/operator/outbox", nil, @op)
    refute Enum.any?(after_ack["messages"], &(&1["id"] == msg["id"]))
    assert {404, _} = call(:post, "/channel/operator/outbox/ack", %{"id" => "nope"}, @op)
    assert {400, _} = call(:post, "/channel/operator/outbox/ack", %{}, @op)
  end

  defp open_signoff do
    holder = "console-holder-#{System.unique_integer([:positive])}"

    descriptor = %{
      "arbiter" => "operator",
      "electorate" => "arbiter",
      "operator_signoff" => "test: a protected action"
    }

    {:ok, p} =
      PipelineServer.propose(
        PipelineServer,
        :mandate,
        %{
          "holder" => holder,
          "action" => "file_read",
          "instance" => "{}",
          "rationale" => "console test",
          "electorate" => "arbiter"
        },
        holder,
        threshold: {:quorum, %{rule: :simple_majority, required: 1}},
        scope: %{descriptor: descriptor, member?: fn a -> a == "operator" end},
        hold_veto: true
      )

    p
  end

  test "a decision over HTTP is cast with the operator's standing; a second one is refused like decide/4" do
    p = open_signoff()

    {200, pending} = call(:get, "/operator/pending", nil, @op)
    assert entry = Enum.find(pending["signoffs"], &(&1["ref"] == p.id))
    assert entry["by"] == p.subject["holder"]
    assert is_integer(entry["age_seconds"])

    assert {401, _} =
             call(:post, "/operator/decisions", %{"ref" => p.id, "stance" => "assent"}, @eng)

    assert %Pipeline{status: :open} = PipelineServer.get(p.id)

    {200, body} =
      call(
        :post,
        "/operator/decisions",
        %{"ref" => p.id, "stance" => "assent", "reason" => "looks right"},
        @op
      )

    assert body["decided"] == true
    assert body["as"] == "operator"
    assert body["channel"] == "operator"

    after_op = PipelineServer.get(p.id)
    assert after_op.status == :passed
    rec = Pipeline.effective_position(after_op, "operator")
    assert rec.stance == :assent
    assert rec.defense =~ "operator console (HTTP): looks right"

    {:error, reason} = OperatorSignoff.decide(p.id, :assent, "operator")

    {status, again} =
      call(:post, "/operator/decisions", %{"ref" => p.id, "stance" => "dissent"}, @op)

    assert status in [404, 409]
    assert again["ok"] == false
    assert reason in [:none_pending, :no_match]
  end

  test "an open non-petition pipeline seated on the operator takes the operator's position" do
    {:ok, p} =
      PipelineServer.propose(
        PipelineServer,
        :plan_decompose,
        %{"goal" => "console test plan", "initiative_id" => "init-console-test"},
        "orchestrator:decompose",
        threshold: {:quorum, %{rule: :simple_majority, required: 1}},
        scope: %{descriptor: %{"arbiter" => "operator"}, member?: fn a -> a == "operator" end}
      )

    {200, pending} = call(:get, "/operator/pending", nil, @op)
    assert Enum.any?(pending["pipelines"], &(&1["ref"] == p.id and &1["kind"] == "plan_decompose"))

    {200, body} =
      call(:post, "/operator/decisions", %{"ref" => p.id, "stance" => "dissent"}, @op)

    assert body["as"] == "operator"
    assert PipelineServer.get(p.id).status == :rejected
  end

  test "bad requests" do
    assert {400, _} = call(:post, "/operator/decisions", %{"ref" => "x", "stance" => "maybe"}, @op)
    assert {400, _} = call(:post, "/operator/decisions", %{"stance" => "assent"}, @op)
  end
end
