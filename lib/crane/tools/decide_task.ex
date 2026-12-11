# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.DecideTask do
  @moduledoc """
  Implements the decide_task tool, which lets an allowlisted actor record a terminal decision
  on a board item that a crane generator posted. execute/1 resolves the acting actor from the
  job context, then checks that the actor is allowed, that the status is terminal and not
  archived, that the resolution is at least 20 characters, that the item exists, that it came
  from a decidable generator channel, and that it is still undecided. It then records the
  decision on the board and appends a board_item_decided event to the event log.
  - execute/1: validates the item, status, and resolution, then records and logs the decision.
  - allowed_actors/0: reads the :board_decide_actors application setting, defaulting to
    board-closer.
  - generated?/1: true when an item has a non-empty source_id, a channel in the decidable
    list, and is not a protected channel.
  """

  @behaviour Crane.Tool

  alias Crane.AddressBoard
  alias Crane.ContextBuffer

  @decidable_channels ~w(crane cron governance)
  @min_resolution 20
  @stream "board:decisions"

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:board_decide, :board_read, :eventlog_append],
      note: "one terminal status + resolution on a crane-generated board item; actor-allowlisted"
    )
  end

  @impl true
  def describe do
    %{
      name: "decide_task",
      capabilities: ["decide-task", "board-decision", "close-board-item"],
      description:
        "Record your DECISION on a board item a crane generator posted (auditor, sweep-escalation, " <>
          "curiosity-stuck, mandate-petition, notify …): a terminal status plus the resolution — the " <>
          "evidence you read (tool, record, date) and what was decided. The item ends with your " <>
          "name on it. Refuses non-terminal statuses, items already decided, and items nobody in " <>
          "crane generated. Your identity is taken from your job context.",
      params: [
        %{
          name: "item",
          type: "string",
          required: true,
          description: "the board item id, copied whole (e.g. 'task-12', 'audit-rec-audr-…-1')",
          default: nil
        },
        %{
          name: "status",
          type: "string",
          required: true,
          description:
            "terminal status: resolved, superseded, completed, dropped, done_verified or done_unverified",
          default: nil
        },
        %{
          name: "resolution",
          type: "string",
          required: true,
          description:
            "the evidence and the decision, in one or two sentences — what you read and what it showed",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"item" => item_id, "status" => status, "resolution" => resolution} = params)
      when is_binary(item_id) and is_binary(status) and is_binary(resolution) do
    item_id = String.trim(item_id)
    status = status |> String.trim() |> String.downcase()
    resolution = String.trim(resolution)

    with {:ok, actor} <- acting_actor(params),
         :ok <- allowed_actor(actor),
         :ok <- terminal(status),
         :ok <- says_something(resolution),
         {:ok, item} <- fetch(item_id),
         :ok <- generated(item),
         :ok <- undecided(item) do
      case AddressBoard.record_decision(item_id, status, %{
             "resolution" => resolution,
             "decided_by" => actor
           }) do
        :ok ->
          Crane.EventLog.append(@stream, "board_item_decided", %{
            "item" => item_id,
            "status" => status,
            "decided_by" => actor,
            "job_id" => params["__job_id__"],
            "source_id" => item["source_id"],
            "resolution" => String.slice(resolution, 0, 500)
          })

          {:ok,
           %{
             decided: true,
             item: item_id,
             status: status,
             decided_by: actor,
             title: item["title"],
             note: "Recorded on the board. Read it back with blackboard id=#{item_id}."
           }}

        {:error, :not_found} ->
          {:error, :execution, "item '#{item_id}' is no longer on the board; nothing was written"}

        {:error, reason} ->
          {:error, :execution,
           "the board refused the decision (#{inspect(reason)}); nothing was written"}
      end
    end
  end

  def execute(_),
    do:
      {:error, :schema,
       "requires 'item' (board item id), 'status' (a terminal status) and 'resolution' (the evidence and the decision)"}

  @spec allowed_actors() :: [String.t()]
  def allowed_actors do
    case Application.get_env(:crane, :board_decide_actors, ["board-closer"]) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp allowed_actor(actor) do
    if actor in allowed_actors() do
      :ok
    else
      {:error, :schema,
       "decide_task is not enabled for actor #{inspect(actor)} — a standing setting, not a transient " <>
         "error, so do not retry it. Enabled: #{Enum.join(allowed_actors(), ", ")}. To have an item " <>
         "decided, say what you found in your result or ask the board-closer."}
    end
  end

  defp terminal("archived"),
    do:
      {:error, :schema,
       "'archived' is a move, not a decision — use resolved, superseded, completed, dropped or done_verified"}

  defp terminal(status) do
    if AddressBoard.terminal_status?(status),
      do: :ok,
      else:
        {:error, :schema,
         "'#{status}' is not a terminal status. A decision ends the item: resolved, superseded, " <>
           "completed, dropped, done_verified or done_unverified. To leave it open, decide nothing and say why."}
  end

  defp says_something(resolution) do
    if String.length(resolution) >= @min_resolution,
      do: :ok,
      else:
        {:error, :schema,
         "the resolution must name the evidence and the decision (at least #{@min_resolution} characters): " <>
           "what you read, in which record, and what it showed"}
  end

  defp fetch(item_id) do
    case AddressBoard.get(item_id) do
      nil ->
        {:error, :execution,
         "item '#{item_id}' not found on the board (ids are exact: copy it whole)"}

      item ->
        {:ok, item}
    end
  rescue
    _ -> {:error, :execution, "the coordination board is unavailable; nothing was written"}
  catch
    :exit, _ -> {:error, :execution, "the coordination board is unavailable; nothing was written"}
  end

  @spec generated?(map()) :: boolean()
  def generated?(item) when is_map(item) do
    source = item["source_id"]
    channel = item["channel"]

    is_binary(source) and source != "" and channel in @decidable_channels and
      not Crane.Governance.Protected.channel?(channel)
  end

  def generated?(_), do: false

  defp generated(item) do
    if generated?(item),
      do: :ok,
      else:
        {:error, :schema,
         "item '#{item["id"]}' was not posted by a crane generator (channel #{inspect(item["channel"])}, " <>
           "source #{inspect(item["source_id"])}) — it is decided by whoever posted it, not here"}
  end

  defp undecided(item) do
    if AddressBoard.terminal_status?(item["status"]) do
      {:error, :schema,
       "item '#{item["id"]}' is already decided (status #{item["status"]}" <>
         if(is_binary(item["decided_by"]), do: ", by #{item["decided_by"]}", else: "") <>
         ") — a decision is not re-made here"}
    else
      :ok
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — a board decision names its decider"}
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
end
