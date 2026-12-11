# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ReleaseTaskToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.AddressBoard
  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Tools.ReleaseTask

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp job_for(actor) do
    job_id = uid("release-task-job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "release_task test"})
    job_id
  end

  defp board_item(attrs \\ %{}) do
    {:ok, item} =
      AddressBoard.create(
        Map.merge(
          %{
            "id" => uid("rt-item"),
            "title" => "test item",
            "role" => "actor",
            "channel" => "governance",
            "status" => "pending"
          },
          attrs
        )
      )

    item
  end

  defp claimed_by(actor, attrs \\ %{}) do
    item = board_item(attrs)
    :ok = AddressBoard.claim(item["id"], actor)
    item
  end

  test "release_task resolves via the hyphenated builtin id" do
    assert ReleaseTask = EDS.resolve_tool_module("release_task")
    assert "release_task" in EDS.list_tools()
    assert {:direct, "release-task", ReleaseTask} = EDS.dispatch("release-task")
  end

  test "identity is fail-closed" do
    item = claimed_by(uid("rt-holder"))

    assert {:error, :unattributable, msg} = ReleaseTask.execute(%{"item" => item["id"]})
    assert msg =~ "__job_id__"

    assert {:error, :unattributable, _} =
             ReleaseTask.execute(%{
               "item" => item["id"],
               "__job_id__" => uid("never-registered")
             })

    assert AddressBoard.get(item["id"])["status"] == "in_progress"
  end

  test "the claimant releases; the item is pending, unclaimed and claimable again" do
    actor = uid("rt-actor")
    job_id = job_for(actor)
    item = claimed_by(actor)

    assert AddressBoard.get(item["id"])["status"] == "in_progress"

    assert {:ok, result} =
             ReleaseTask.execute(%{
               "__job_id__" => job_id,
               "item" => item["id"],
               "reason" => "wrong specialization"
             })

    assert result.released
    assert result.item == item["id"]
    assert result.actor == actor
    assert result.title == "test item"
    assert result.next_step =~ "open to anyone"

    board = AddressBoard.get(item["id"])
    assert board["status"] == "pending"
    assert board["claimed_by"] == nil

    assert [%{"actor" => ^actor, "reason" => "wrong specialization", "at" => at}] =
             board["releases"]

    assert is_binary(at)
    peer = uid("rt-peer")
    assert :ok = AddressBoard.claim(item["id"], peer)
    assert AddressBoard.get(item["id"])["claimed_by"] == peer
  end

  test "a release without a reason is still accepted and recorded" do
    actor = uid("rt-actor")
    item = claimed_by(actor)

    assert {:ok, %{released: true, reason: nil}} =
             ReleaseTask.execute(%{"__job_id__" => job_for(actor), "item" => item["id"]})

    assert [%{"actor" => ^actor, "reason" => nil}] = AddressBoard.get(item["id"])["releases"]
  end

  test "repeated claim/release cycles accumulate a trail rather than looking untouched" do
    first = uid("rt-first")
    second = uid("rt-second")
    item = claimed_by(first)

    assert {:ok, _} =
             ReleaseTask.execute(%{
               "__job_id__" => job_for(first),
               "item" => item["id"],
               "reason" => "blocked"
             })

    :ok = AddressBoard.claim(item["id"], second)

    assert {:ok, _} =
             ReleaseTask.execute(%{
               "__job_id__" => job_for(second),
               "item" => item["id"],
               "reason" => "out of budget"
             })

    assert [%{"actor" => ^first, "reason" => "blocked"}, %{"actor" => ^second}] =
             AddressBoard.get(item["id"])["releases"]
  end

  test "you cannot release another actor's claim" do
    holder = uid("rt-holder")
    meddler = uid("rt-meddler")
    item = claimed_by(holder)

    assert {:error, msg} =
             ReleaseTask.execute(%{"__job_id__" => job_for(meddler), "item" => item["id"]})

    assert msg =~ holder
    assert msg =~ "not by you"

    board = AddressBoard.get(item["id"])
    assert board["claimed_by"] == holder
    assert board["status"] == "in_progress"
  end

  test "an unclaimed item has nothing to release, and the refusal points at drop_pickup" do
    item = board_item()

    assert {:error, msg} =
             ReleaseTask.execute(%{"__job_id__" => job_for(uid("rt-actor")), "item" => item["id"]})

    assert msg =~ "not claimed by anyone"
    assert msg =~ "drop_pickup"
  end

  test "finished work cannot be handed back" do
    actor = uid("rt-actor")
    item = claimed_by(actor)
    :ok = AddressBoard.update_status(item["id"], "done")

    assert {:error, msg} =
             ReleaseTask.execute(%{"__job_id__" => job_for(actor), "item" => item["id"]})

    assert msg =~ "already finished"
    assert AddressBoard.get(item["id"])["status"] == "done"
  end

  test "releasing an item addressed to you keeps the assignment, and says to decline it too" do
    actor = uid("rt-assignee")
    item = claimed_by(actor, %{"addressee" => actor})

    assert {:ok, result} =
             ReleaseTask.execute(%{"__job_id__" => job_for(actor), "item" => item["id"]})

    assert result.next_step =~ "decline_task"
    board = AddressBoard.get(item["id"])
    assert board["addressee"] == actor
    assert board["status"] == "pending"
    assert board["claimed_by"] == nil
  end

  test "unknown items and bad params are clean errors" do
    job_id = job_for(uid("rt-lost"))

    assert {:error, msg} =
             ReleaseTask.execute(%{"__job_id__" => job_id, "item" => uid("no-such")})

    assert msg =~ "not found"

    assert {:error, :schema, _} = ReleaseTask.execute(%{"__job_id__" => job_id})
    assert {:error, :schema, _} = ReleaseTask.execute(%{"__job_id__" => job_id, "item" => ""})
  end

  test "a self-reported 'actor' param is visibly ignored" do
    actor = uid("rt-actor")
    item = claimed_by(actor)

    assert {:ok, result} =
             ReleaseTask.execute(%{
               "__job_id__" => job_for(actor),
               "item" => item["id"],
               "actor" => "somebody-else"
             })

    assert result.actor == actor
    assert result.note =~ "ignored"
  end
end
