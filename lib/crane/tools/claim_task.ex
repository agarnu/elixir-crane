# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ClaimTask do
  @moduledoc """
  Tool that lets an actor claim a pending work item on the coordination board so other actors
  do not duplicate it. The acting identity is resolved from the job's context rather than from
  request parameters, and the claim is refused when that identity cannot be attributed. Only
  items with role 'actor' that are unaddressed or addressed to the acting actor can be
  claimed. Re-claiming an item the actor already holds refreshes its heartbeat instead. The
  result lists other actors' existing pickups, and any self-reported actor parameter is
  flagged as ignored.
  - execute/1: claims the item named by the 'item' parameter and returns its claim status,
    title, and next step
  - describe/0: gives the tool name, capabilities, and the 'item' parameter schema
  - manifest/0: declares the governance and board-read reach the tool needs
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
      name: "claim_task",
      capabilities: ["claim-task", "exclusive-work-claim"],
      description:
        "Claim a pending work item from the coordination board (see the " <>
          "addressed_to_me and compromise_work sections of governance_board " <>
          "for items you can claim). Claiming marks the item in_progress " <>
          "under your name so others don't duplicate the work. You can only " <>
          "claim actor-role items that are unaddressed or addressed to you. " <>
          "Claiming an item you already hold refreshes its heartbeat. " <>
          "Your identity is taken from your job context.",
      params: [
        %{
          name: "item",
          type: "string",
          required: true,
          description: "the board item id to claim (e.g. 'task-123')",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"item" => item_id} = params) when is_binary(item_id) and item_id != "" do
    with {:ok, actor} <- acting_actor(params),
         {:ok, item} <- fetch(item_id),
         :ok <- not_already_mine(item, actor, params),
         :ok <- eligible(item, actor) do
      case AddressBoard.claim(item_id, actor) do
        :ok ->
          {:ok,
           flag_ignored_actor(
             %{
               claimed: true,
               item: item_id,
               claimed_by: actor,
               title: item["title"],
               next_step: item["next_step"]
             }
             |> note_existing_pickups(item, actor),
             params
           )}

        {:error, :not_pending} ->
          holder = (AddressBoard.get(item_id) || %{})["claimed_by"]

          {:error,
           "item '#{item_id}' is no longer pending" <>
             if(is_binary(holder), do: " — already claimed by #{holder}", else: "")}

        {:error, :not_found} ->
          {:error, "item '#{item_id}' not found on the board"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "requires 'item' (string): the board item id to claim"}

  defp note_existing_pickups(result, item, actor) do
    case Enum.reject(pickup_list(item), &(&1["actor"] == actor)) do
      [] ->
        result

      others ->
        Map.put(
          result,
          :already_working,
          Enum.map(others, &Map.take(&1, ["actor", "since", "note"]))
        )
    end
  end

  defp not_already_mine(
         %{"id" => id, "claimed_by" => actor, "status" => "in_progress"},
         actor,
         params
       ) do
    case AddressBoard.heartbeat(id, actor) do
      {:ok, item} ->
        {:ok,
         flag_ignored_actor(
           %{
             claimed: true,
             heartbeat: true,
             item: id,
             claimed_by: actor,
             claim: AddressBoard.claim_liveness(item)
           },
           params
         )}

      {:error, reason} ->
        {:error, "could not refresh your claim on '#{id}': #{inspect(reason)}"}
    end
  end

  defp not_already_mine(_item, _actor, _params), do: :ok

  defp pickup_list(item) do
    case Map.get(item, "pickups") do
      list when is_list(list) -> list
      _ -> []
    end
  end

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
           "only role 'actor' items are claimable by actors"}

      Map.get(item, "addressee") not in [nil, actor] ->
        {:error,
         "item '#{item["id"]}' is addressed to '#{item["addressee"]}', not to you — " <>
           "claims cannot intercept another's assignment"}

      item["status"] != "pending" ->
        holder = item["claimed_by"]

        {:error,
         "item '#{item["id"]}' is #{item["status"]}" <>
           if(is_binary(holder), do: " (claimed by #{holder})", else: "")}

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
           "claiming shared work requires attributable identity"}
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
