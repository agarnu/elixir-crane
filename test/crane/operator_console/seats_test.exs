# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.OperatorConsole.SeatsTest do
  use ExUnit.Case, async: false

  alias Crane.Governance.{Escalation, PlaneSecession, SpawnProposal}
  alias Crane.Mandate.Petition
  alias Crane.Orchestrator.CompromiseBridge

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

  defp seats do
    [
      Petition.arbiter_for("some-actor"),
      PlaneSecession.arbiter_for("some-actor"),
      SpawnProposal.triage_arbiter(),
      CompromiseBridge.arbiter(),
      Escalation.owner()
    ]
  end

  test "default seats fall to the operator when no engineer is configured" do
    Application.put_env(:crane, :engineer_channel_enabled, false)
    assert Enum.uniq(seats()) == ["operator"]
  end

  test "control: the same seats go to the engineer when it is enabled" do
    Application.put_env(:crane, :engineer_channel_enabled, true)
    assert Enum.uniq(seats()) == ["engineer"]
  end

  test "an item left for the engineer shows in the operator's pending list only without an engineer" do
    {:ok, item} =
      Crane.AddressBoard.create(%{
        "title" => "seat test #{System.unique_integer([:positive])}",
        "role" => "user",
        "addressee" => "engineer",
        "channel" => "crane",
        "status" => "pending"
      })

    ids = fn -> Enum.map(Crane.Operator.Console.pending().board, & &1["id"]) end

    Application.put_env(:crane, :engineer_channel_enabled, false)
    assert item["id"] in ids.()

    Application.put_env(:crane, :engineer_channel_enabled, true)
    refute item["id"] in ids.()
  end
end
