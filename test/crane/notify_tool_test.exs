# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.NotifyToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.AddressBoard
  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Tools.Notify

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp job_for(actor) do
    job_id = uid("notify-job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "notify test"})
    job_id
  end

  defp valid_params(job_id, overrides \\ %{}) do
    Map.merge(
      %{
        "__job_id__" => job_id,
        "to" => uid("recipient"),
        "title" => uid("please advise"),
        "context" => "blocked on a judgment call in a test"
      },
      overrides
    )
  end

  test "notify resolves as a builtin tool" do
    assert Notify = EDS.resolve_tool_module("notify")
    assert "notify" in EDS.list_tools()
  end

  test "identity is fail-closed" do
    assert {:error, :unattributable, _} =
             Notify.execute(%{"to" => "engineer", "title" => "t", "context" => "c"})

    assert {:error, :unattributable, _} =
             Notify.execute(%{
               "to" => "engineer",
               "title" => "t",
               "context" => "c",
               "__job_id__" => uid("never-registered")
             })
  end

  test "schema errors: missing and empty required params" do
    assert {:error, :schema, _} = Notify.execute(%{"to" => "engineer"})

    job_id = job_for(uid("actor"))

    assert {:error, :schema, _} =
             Notify.execute(valid_params(job_id, %{"title" => "   "}))
  end

  test "creates an addressed, pending item that for_addressee/1 returns" do
    sender = uid("asker")
    job_id = job_for(sender)
    recipient = uid("recipient")

    params = valid_params(job_id, %{"to" => recipient, "kind" => "escalation"})

    assert {:ok, result} = Notify.execute(params)
    assert result.notified
    assert result.addressee == recipient

    item = AddressBoard.get(result.item)
    assert item["addressee"] == recipient
    assert item["from"] == sender
    assert item["kind"] == "escalation"
    assert item["priority"] == "high"
    assert item["status"] == "pending"
    assert String.starts_with?(item["title"], "[escalation]")
    assert item["job_id"] == job_id

    assert Enum.any?(AddressBoard.for_addressee(recipient), &(&1["id"] == result.item))
  end

  test "unknown kind falls back to question; addressee 'engineer' gets role user" do
    job_id = job_for(uid("asker"))

    assert {:ok, result} =
             Notify.execute(valid_params(job_id, %{"to" => "engineer", "kind" => "demand"}))

    item = AddressBoard.get(result.item)
    assert item["kind"] == "question"
    assert item["role"] == "user"
    assert item["priority"] == "normal"
  end

  test "pending-scoped dedup: identical ask is refused while unanswered, allowed after resolution" do
    job_id = job_for(uid("asker"))
    params = valid_params(job_id)

    assert {:ok, %{notified: true, item: first_id}} = Notify.execute(params)
    assert {:ok, %{notified: false, duplicate: true, item: ^first_id}} = Notify.execute(params)
    AddressBoard.update_status(first_id, "done")
    assert {:ok, %{notified: true, item: second_id}} = Notify.execute(params)
    assert second_id != first_id
  end
end
