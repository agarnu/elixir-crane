# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.StatusChangeNotifierTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.AddressBoard
  alias Crane.StatusChangeNotifier

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  test "notify/5 creates an addressed fyi item with fact + reason" do
    actor = uid("member")
    fact = "group '#{uid("g")}' was dissolved"

    assert {:ok, item_id} =
             StatusChangeNotifier.notify(
               actor,
               "group_dissolved",
               fact,
               "its plane was dissolved"
             )

    item = AddressBoard.get(item_id)
    assert item["addressee"] == actor
    assert item["kind"] == "fyi"
    assert item["role"] == "actor"
    assert item["status"] == "pending"
    assert item["from"] == "system:status_change"
    assert item["title"] == "[status] #{fact}"
    assert item["context"] =~ fact
    assert item["context"] =~ "its plane was dissolved"
    assert "status-change" in item["tags"]
    assert "group_dissolved" in item["tags"]
    assert Enum.any?(AddressBoard.for_addressee(actor), &(&1["id"] == item_id))
  end

  test "user/operator/engineer route to role 'user' (Notify's rule verbatim)" do
    fact = "plane '#{uid("p")}' was dissolved"

    assert {:ok, item_id} = StatusChangeNotifier.notify("engineer", "plane_dissolved", fact, "test")
    assert AddressBoard.get(item_id)["role"] == "user"
  end

  test ":source and :next_step options are recorded on the item" do
    actor = uid("member")
    fact = "group '#{uid("g")}' rescoped"

    assert {:ok, item_id} =
             StatusChangeNotifier.notify(actor, "group_rescoped", fact, "vote passed",
               source: "system:group_rescope",
               next_step: "review your group's remaining scope"
             )

    item = AddressBoard.get(item_id)
    assert item["from"] == "system:group_rescope"
    assert item["next_step"] == "review your group's remaining scope"
  end

  test "pending-scoped dedup: identical fact is refused while pending, allowed after resolution" do
    actor = uid("member")
    fact = "group '#{uid("g")}' was dissolved"

    assert {:ok, first_id} = StatusChangeNotifier.notify(actor, "group_dissolved", fact, "r")
    assert {:ok, :duplicate} = StatusChangeNotifier.notify(actor, "group_dissolved", fact, "r")

    AddressBoard.update_status(first_id, "done")
    assert {:ok, second_id} = StatusChangeNotifier.notify(actor, "group_dissolved", fact, "r")
    assert second_id != first_id
  end

  test "bad args come back as values, never raises" do
    assert {:error, :bad_args} = StatusChangeNotifier.notify(nil, "t", "f", "r")
    assert {:error, :bad_args} = StatusChangeNotifier.notify("a", :atom, "f", "r")
    assert {:error, :empty_fields} = StatusChangeNotifier.notify("   ", "t", "f", "r")
    assert {:error, :empty_fields} = StatusChangeNotifier.notify("a", "t", "  ", "r")
  end

  test "notify_all/5 delivers per-recipient, dedups blanks, and counts honestly" do
    fact = "group '#{uid("g")}' was dissolved"
    a = uid("ada")
    b = uid("bob")
    assert {:ok, _} = StatusChangeNotifier.notify(a, "group_dissolved", fact, "r")

    assert {:ok, %{delivered: 1, duplicate: 1, failed: 0}} =
             StatusChangeNotifier.notify_all([a, b, b, "", nil], "group_dissolved", fact, "r")

    assert Enum.any?(AddressBoard.for_addressee(b), &(&1["title"] == "[status] #{fact}"))
  end

  test "source_id/3 is deterministic and input-sensitive" do
    assert StatusChangeNotifier.source_id("a", "t", "f") ==
             StatusChangeNotifier.source_id("a", "t", "f")

    assert StatusChangeNotifier.source_id("a", "t", "f") !=
             StatusChangeNotifier.source_id("a", "t", "g")

    assert String.starts_with?(StatusChangeNotifier.source_id("a", "t", "f"), "status-change:")
  end
end
