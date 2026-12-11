# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.OperatorConsole.AttentionTest do
  use ExUnit.Case, async: false

  alias Crane.Channels.Outbox
  alias Crane.Governance.Pipeline
  alias Crane.Mandate.Petition
  alias Crane.{Attention, Principals}

  setup do
    prev = Application.fetch_env(:crane, :engineer_channel_enabled)

    on_exit(fn ->
      case prev do
        {:ok, v} -> Application.put_env(:crane, :engineer_channel_enabled, v)
        :error -> Application.delete_env(:crane, :engineer_channel_enabled)
      end
    end)

    :ok
  end

  defp engineer(enabled?), do: Application.put_env(:crane, :engineer_channel_enabled, enabled?)

  defp mentioning(principal, marker),
    do: Enum.filter(Outbox.pending(principal), &String.contains?(&1.text, marker))

  test "responsible/0 flips with the engineer setting" do
    engineer(true)
    assert Principals.responsible() == "engineer"
    engineer(false)
    assert Principals.responsible() == "operator"
    Application.delete_env(:crane, :engineer_channel_enabled)
    assert Principals.responsible() == "operator"
    Application.put_env(:crane, :engineer_channel_enabled, "true")
    assert Principals.responsible() == "operator"
  end

  test "blocked/1 goes to the operator without an engineer, to the engineer with one" do
    engineer(false)
    m1 = "attn-#{System.unique_integer([:positive])}"
    assert :ok = Attention.blocked(%{question: "decide #{m1}", context: %{job_id: "job-1"}})
    assert [msg] = mentioning("operator", m1)
    assert msg.text =~ "BLOCKED [job: job-1]"
    assert msg.kind == "blocked"
    assert mentioning("engineer", m1) == []

    engineer(true)
    m2 = "attn-#{System.unique_integer([:positive])}"
    assert :ok = Attention.needs_clarification(%{question: "look at #{m2}"})
    assert [_] = mentioning("engineer", m2)
    assert mentioning("operator", m2) == []
  end

  test "an explicit :to wins over the default" do
    engineer(true)
    m = "attn-#{System.unique_integer([:positive])}"
    assert :ok = Attention.blocked(%{question: m, to: "operator"})
    assert [_] = mentioning("operator", m)
    assert mentioning("engineer", m) == []
  end

  defp petition(id) do
    holder = "attn-holder-#{System.unique_integer([:positive])}"
    arbiter = Petition.arbiter_for(holder)

    descriptor = %{
      "arbiter" => arbiter,
      "electorate" => "arbiter",
      "operator_signoff" => "test reason"
    }

    p = %Pipeline{
      id: id,
      kind: :mandate,
      status: :open,
      subject: %{"holder" => holder, "action" => "file_read", "instance" => "{}"},
      scope: %{descriptor: descriptor, member?: fn a -> a == arbiter end},
      proposed_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    {p, descriptor}
  end

  test "a blocked petition: exactly one outbox message for the operator when no engineer" do
    engineer(false)
    id = "pipe-mandate-op#{System.unique_integer([:positive])}"
    {p, d} = petition(id)
    assert d["arbiter"] == "operator"
    :ok = Petition.notify_arbiter(p, d)
    assert [msg] = mentioning("operator", id)
    assert msg.text =~ "/operator/decisions"
    assert mentioning("engineer", id) == []
  end

  test "a blocked petition: exactly one outbox message for the engineer when it is enabled" do
    engineer(true)
    id = "pipe-mandate-en#{System.unique_integer([:positive])}"
    {p, d} = petition(id)
    assert d["arbiter"] == "engineer"
    :ok = Petition.notify_arbiter(p, d)
    assert [_] = mentioning("engineer", id)
    assert mentioning("operator", id) == []
  end
end
