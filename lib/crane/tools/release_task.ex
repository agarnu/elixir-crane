# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ReleaseTask do
  @moduledoc """
  Tool module that lets the acting actor give back a board item it has claimed, with an
  optional reason. The item returns to pending and unclaimed so another actor, or the same
  actor later, can pick it up. The acting actor is resolved from the job context, and any
  self-reported actor parameter is ignored and flagged in the result. Releases are rejected
  when the item is unclaimed, held by another actor, already finished, or not found. When the
  item was addressed to the releasing actor, the result points to decline_task as the way to
  step off the assignment entirely.
  - describe/0 returns the tool name, its capabilities, and the item and reason parameters.
  - manifest/0 declares governance reach.
  - execute/1 calls AddressBoard.release/3 and returns a released result with a next_step
    message.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance])
  end

  alias Crane.AddressBoard
  alias Crane.ContextBuffer

  @impl true
  def describe do
    %{
      name: "release_task",
      capabilities: ["task-release", "give-back-claimed-task", "board-task-handoff"],
      description:
        "Give back a task you claimed but will not finish, with a reason. " <>
          "The item returns to pending and unclaimed so someone else (or you, " <>
          "later) can take it — this is the honest alternative to quietly " <>
          "dropping it, which nobody can see. You may only release an item you " <>
          "currently hold. If the item was also addressed to you and you want " <>
          "off the assignment itself, use decline_task as well. Your identity " <>
          "is taken from your job context.",
      params: [
        %{
          name: "item",
          type: "string",
          required: true,
          description: "the board item id you claimed",
          default: nil
        },
        %{
          name: "reason",
          type: "string",
          required: false,
          description:
            "why you are handing it back (wrong specialization, blocked, out of " <>
              "budget…) — whoever picks it up next sees this",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"item" => item_id} = params) when is_binary(item_id) and item_id != "" do
    with {:ok, actor} <- acting_actor(params) do
      case AddressBoard.release(item_id, actor, params["reason"]) do
        {:ok, updated} ->
          {:ok,
           flag_ignored_actor(
             %{
               released: true,
               item: item_id,
               actor: actor,
               reason: params["reason"],
               title: updated["title"],
               next_step: next_step(updated, actor)
             },
             params
           )}

        {:error, {:not_claimant, nil}} ->
          {:error,
           "item '#{item_id}' is not claimed by anyone — there is nothing for you " <>
             "to release (to stop a non-exclusive pickup, use drop_pickup instead)"}

        {:error, {:not_claimant, holder}} ->
          {:error,
           "item '#{item_id}' is claimed by '#{holder}', not by you — you cannot " <>
             "release another actor's work"}

        {:error, :terminal} ->
          {:error, "item '#{item_id}' is already finished — nothing to hand back"}

        {:error, :not_found} ->
          {:error, "item '#{item_id}' not found on the board"}
      end
    end
  end

  def execute(_),
    do: {:error, :schema, "requires 'item' (string): the board item id you claimed"}

  defp next_step(item, actor) do
    if Map.get(item, "addressee") == actor do
      "the item is pending and unclaimed again, but it is still addressed to " <>
        "you, so only you can claim it — if you want off the assignment too, " <>
        "call decline_task on it so whoever asked learns of your refusal"
    else
      "the item is pending and unclaimed again, open to anyone; your reason is " <>
        "recorded for whoever picks it up next"
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "releasing claimed work requires attributable identity"}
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
        :note,
        "self-reported 'actor' param ignored; identity comes from job context"
      )

  defp flag_ignored_actor(result, _params), do: result
end
