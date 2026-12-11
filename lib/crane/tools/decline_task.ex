# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.DeclineTask do
  @moduledoc """
  Lets an actor refuse a board item addressed to it, with an optional reason that the asker
  can see. The acting actor is resolved from the job context, not from parameters, and any
  self-reported actor value is ignored and flagged. A successful refusal returns the item to
  the open board for anyone to claim. The tool returns an error when the item is not addressed
  to the caller, is already finished, is not found on the board, or when the acting actor
  cannot be determined.
  - execute/1 requires an item id and accepts an optional reason
  - manifest/0 declares governance reach
  - describe/0 publishes the tool name, capabilities, and parameter schema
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
      name: "decline_task",
      capabilities: ["decline-task", "work-refusal"],
      description:
        "Decline work that is addressed to you, with a reason. Use this " <>
          "instead of ignoring it: the actor who assigned or asked will see " <>
          "your refusal, whereas silence tells them nothing. You may always " <>
          "decline, including work assigned by a group leader — nobody in this " <>
          "system can compel you to work. The item goes back on the open board " <>
          "for anyone to claim. Your identity is taken from your job context.",
      params: [
        %{
          name: "item",
          type: "string",
          required: true,
          description: "the board item id addressed to you",
          default: nil
        },
        %{
          name: "reason",
          type: "string",
          required: false,
          description:
            "why you are declining (busy, wrong specialization, disagree with the work…) " <>
              "— the asker sees this",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"item" => item_id} = params) when is_binary(item_id) and item_id != "" do
    with {:ok, actor} <- acting_actor(params) do
      case AddressBoard.decline(item_id, actor, params["reason"]) do
        {:ok, updated} ->
          {:ok,
           flag_ignored_actor(
             %{
               declined: true,
               item: item_id,
               actor: actor,
               reason: params["reason"],
               title: updated["title"],
               next_step:
                 "the item is unaddressed again and open to anyone; " <>
                   "your refusal is recorded for whoever asked"
             },
             params
           )}

        {:error, :not_addressee} ->
          {:error,
           "item '#{item_id}' is not addressed to you — there is nothing for you " <>
             "to decline (an unaddressed item needs no refusal; simply do not claim it)"}

        {:error, :terminal} ->
          {:error, "item '#{item_id}' is already finished"}

        {:error, :not_found} ->
          {:error, "item '#{item_id}' not found on the board"}
      end
    end
  end

  def execute(_),
    do: {:error, :schema, "requires 'item' (string): the board item id addressed to you"}

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "declining assigned work requires attributable identity"}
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
