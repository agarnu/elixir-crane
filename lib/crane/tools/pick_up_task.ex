# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.PickUpTask do
  @moduledoc """
  Tool that lets an actor signal work on an unassigned board item without taking exclusive
  ownership, so several actors can share an item. It checks that the item is actor work, not
  addressed to someone else, and not finished, then records or withdraws a pickup on the
  address board. The acting actor comes from the job's context metadata, and a self-reported
  actor parameter is ignored. Notes are trimmed and capped at 280 characters. When another
  actor holds an exclusive claim, the result carries an advisory warning, and results list the
  other actors still on the item.
  - describe/0 exposes the name pick_up_task and the item, action, and note parameters.
  - execute/1 runs the eligibility checks before calling AddressBoard.pick_up/3 or
    AddressBoard.drop_pickup/2.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance, :board_read])
  end

  alias Crane.AddressBoard
  alias Crane.ContextBuffer

  @impl true
  def describe do
    %{
      name: "pick_up_task",
      capabilities: ["pick-up-task", "stigmergic-pickup"],
      description:
        "Signal that you are working on an unassigned board item WITHOUT " <>
          "taking it from anyone. Unlike claim_task, this does not block " <>
          "others: several actors may work the same item, and you will see " <>
          "who else is on it. Use this for work you picked up yourself " <>
          "because it fits you (see the open_work section of " <>
          "governance_board); use claim_task instead when you want exclusive " <>
          "ownership. Pass action 'drop' to withdraw your pickup. Your " <>
          "identity is taken from your job context.",
      params: [
        %{
          name: "item",
          type: "string",
          required: true,
          description: "the board item id to pick up (e.g. 'task-123')",
          default: nil
        },
        %{
          name: "action",
          type: "string",
          required: false,
          description: "'pick_up' (default) to signal you are working on it, 'drop' to withdraw",
          default: "pick_up"
        },
        %{
          name: "note",
          type: "string",
          required: false,
          description: "optional short note on what angle you are taking, shown to other actors",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"item" => item_id} = params) when is_binary(item_id) and item_id != "" do
    with {:ok, action} <- action(params),
         {:ok, actor} <- acting_actor(params),
         {:ok, item} <- fetch(item_id),
         :ok <- eligible(item, actor) do
      run(action, item_id, item, actor, params)
    end
  end

  def execute(_), do: {:error, :schema, "requires 'item' (string): the board item id to pick up"}

  defp run(:pick_up, item_id, item, actor, params) do
    note = params |> Map.get("note") |> normalize_note()

    case AddressBoard.pick_up(item_id, actor, note) do
      {:ok, pickups} ->
        {:ok,
         flag_ignored_actor(
           %{
             picked_up: true,
             item: item_id,
             actor: actor,
             title: item["title"],
             next_step: item["next_step"],
             also_working: others(pickups, actor),
             exclusive: false
           }
           |> exclusivity_warning(item),
           params
         )}

      {:error, :terminal} ->
        {:error, "item '#{item_id}' is already finished (#{item["status"]}) — nothing to pick up"}

      {:error, :not_found} ->
        {:error, "item '#{item_id}' not found on the board"}
    end
  end

  defp run(:drop, item_id, _item, actor, params) do
    case AddressBoard.drop_pickup(item_id, actor) do
      {:ok, pickups} ->
        {:ok,
         flag_ignored_actor(
           %{dropped: true, item: item_id, actor: actor, still_working: others(pickups, actor)},
           params
         )}

      {:error, :not_picked_up} ->
        {:error, "you had no pickup on item '#{item_id}' to drop"}

      {:error, :not_found} ->
        {:error, "item '#{item_id}' not found on the board"}
    end
  end

  defp exclusivity_warning(result, item) do
    case item["claimed_by"] do
      holder when is_binary(holder) and holder != "" ->
        Map.put(
          result,
          :note,
          "heads up: '#{holder}' holds an exclusive claim on this item " <>
            "(status #{item["status"]}) — your pickup is advisory only"
        )

      _ ->
        result
    end
  end

  defp others(pickups, actor) do
    pickups
    |> Enum.reject(&(&1["actor"] == actor))
    |> Enum.map(&Map.take(&1, ["actor", "since", "note"]))
  end

  defp action(params) do
    case params |> Map.get("action", "pick_up") |> to_string() |> String.downcase() do
      a when a in ["pick_up", "pickup", "", "claim"] -> {:ok, :pick_up}
      a when a in ["drop", "release", "withdraw"] -> {:ok, :drop}
      other -> {:error, :schema, "unknown action #{inspect(other)} — use 'pick_up' or 'drop'"}
    end
  end

  defp normalize_note(note) when is_binary(note) do
    case String.trim(note) do
      "" -> nil
      trimmed -> String.slice(trimmed, 0, 280)
    end
  end

  defp normalize_note(_), do: nil

  defp fetch(item_id) do
    case AddressBoard.get(item_id) do
      nil -> {:error, "item '#{item_id}' not found on the board"}
      item -> {:ok, item}
    end
  rescue
    _ -> {:error, "the coordination board is unavailable"}
  catch
    :exit, _ -> {:error, "the coordination board is unavailable"}
  end

  defp eligible(item, actor) do
    cond do
      Map.get(item, "role") != "actor" ->
        {:error,
         "item '#{item["id"]}' is not actor work (role: #{inspect(item["role"])}) — " <>
           "only role 'actor' items can be picked up by actors"}

      Map.get(item, "addressee") not in [nil, actor] ->
        {:error,
         "item '#{item["id"]}' is addressed to '#{item["addressee"]}', not to you — " <>
           "pickups are for unassigned work, not another's assignment"}

      true ->
        :ok
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "signalling work on shared items requires attributable identity"}
    end
  end

  defp acting_actor(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp flag_ignored_actor(result, %{"actor" => _}),
    do:
      Map.put(
        result,
        :identity_note,
        "self-reported 'actor' param ignored; identity comes from job context"
      )

  defp flag_ignored_actor(result, _params), do: result
end
