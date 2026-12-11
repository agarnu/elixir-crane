# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Blackboard do
  @moduledoc """
  Read-only tool that returns one item from the shared coordination blackboard
  (Crane.AddressBoard) by its exact id, as it currently stands. Done and archived items are
  returned, and string fields longer than 2000 characters are clipped. A missing id yields
  found: false with up to five ids that contain the requested text, while a failed read is
  reported as an execution error rather than as absence. The manifest declares board_read
  reach and writes nothing.
  - execute/1: trims the id and reads it; a missing or empty id returns a schema error
  - read/1: calls the configured get function and converts ArgumentError into an error tuple
  - similar/1: lists up to five board ids containing the requested id, case-insensitively;
    failures are recorded with FailSoft and yield an empty list
  - Config keys :blackboard_get_fn and :blackboard_all_fn under :crane override the
    AddressBoard lookups
  """

  @behaviour Crane.Tool

  alias Crane.AddressBoard
  @field_clip 2_000
  @similar_max 5

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:board_read],
      note: "read-only: one Crane.AddressBoard item by id; nothing is written"
    )
  end

  @impl true
  def describe do
    %{
      name: "blackboard",
      capabilities: ["blackboard", "board-item", "work-board", "coordination-board"],
      description:
        "Read one item on the shared coordination blackboard by its id: title, status, next_step, " <>
          "context and the rest, as it stands now. Read-only. Not governance_board (votes and " <>
          "your own addressed work).",
      params: [
        %{
          name: "id",
          type: "string",
          required: true,
          description: "the board item id, copied whole",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"id" => id}) when is_binary(id) and id != "" do
    id = String.trim(id)

    case read(id) do
      {:ok, nil} ->
        near =
          case similar(id) do
            [] -> ""
            ids -> " Ids containing it: " <> Enum.join(ids, ", ") <> "."
          end

        {:ok,
         "found: false — no live blackboard item has exactly the id \"#{id}\" (done and archived items " <>
           "ARE returned; deleted or expired ones are not). Ids are exact: copy it whole." <> near}

      {:ok, item} ->
        {:ok, %{found: true, id: id, item: clip(item)}}

      {:error, reason} ->
        {:error, :execution,
         "the blackboard could not be read (#{reason}). This is NOT evidence about the item: " <>
           "nothing is known either way until the read succeeds."}
    end
  end

  def execute(_),
    do:
      {:error, :schema,
       "id is required: the board item id, e.g. quarterly-report"}

  defp read(id) do
    {:ok, get_fn().(id)}
  rescue
    e in ArgumentError -> {:error, Exception.message(e) |> String.slice(0, 160)}
  end

  defp similar(id) do
    needle = String.downcase(id)

    all_fn().()
    |> Enum.map(&to_string(&1["id"]))
    |> Enum.filter(&String.contains?(String.downcase(&1), needle))
    |> Enum.sort()
    |> Enum.take(@similar_max)
  rescue
    e ->
      Crane.FailSoft.record("blackboard.similar", e)
      []
  end

  defp clip(item) when is_map(item) do
    Map.new(item, fn
      {k, v} when is_binary(v) and byte_size(v) > @field_clip ->
        {k, String.slice(v, 0, @field_clip) <> " …[clipped]"}

      kv ->
        kv
    end)
  end

  defp get_fn, do: Application.get_env(:crane, :blackboard_get_fn, &AddressBoard.get/1)
  defp all_fn, do: Application.get_env(:crane, :blackboard_all_fn, &AddressBoard.all/0)
end
