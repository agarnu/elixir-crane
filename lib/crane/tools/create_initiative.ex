# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CreateInitiative do
  @moduledoc """
  Defines the create_initiative tool, which lets an agent persist a new multi-session goal as
  an initiative. It declares the board and event-log access it needs, the external effect
  keyed on the goal, and the initiative_id receipt. Each creation is stored in drafting status
  and records a created history entry with the rationale, the creating actor, and the
  originating job. The module also opens a standing_request trace for the new initiative.
  Initiatives are not acted on until they are promoted out of drafting.
  - manifest/0 declares reach, effect, receipt, and a note for the permission gate.
  - describe/0 returns the tool name, capabilities, and parameter schema.
  - execute/1 trims and validates goal and rationale, then persists the initiative.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:board_write, :eventlog_append],
      effect: {:external, identity: ["goal"]},
      receipt: ["initiative_id"],
      note:
        "creations always land :drafting — inert to WindowService, append-only, visible and reversible"
    )
  end

  alias Crane.Initiatives
  require Logger

  @impl true
  def describe do
    %{
      name: "create_initiative",
      capabilities: ["initiative-creation", "goal-persistence"],
      description:
        "Create a new persisted initiative (multi-session goal the system should pursue). " <>
          "Use when you identify work that deserves durable, cross-session tracking — a real " <>
          "gap, a recurring need, a multi-step goal. The initiative starts in 'drafting' " <>
          "status and must be reviewed/promoted to active before it is acted on.",
      params: [
        %{
          name: "goal",
          type: "string",
          required: true,
          description: "one-sentence statement of what the initiative should achieve",
          default: nil
        },
        %{
          name: "rationale",
          type: "string",
          required: true,
          description: "why this deserves an initiative: the observed gap/need that motivated it",
          default: nil
        },
        %{
          name: "summary",
          type: "string",
          required: false,
          description: "optional one-paragraph current-state summary",
          default: nil
        },
        %{
          name: "created_by",
          type: "string",
          required: false,
          description: "your actor id (defaults to the job's actor if omitted)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"goal" => goal, "rationale" => rationale} = params)
      when is_binary(goal) and is_binary(rationale) do
    goal = String.trim(goal)
    rationale = String.trim(rationale)

    cond do
      goal == "" or rationale == "" ->
        {:error, :schema, "goal and rationale cannot be empty"}

      true ->
        created_by =
          first_present([
            Map.get(params, "created_by"),
            Map.get(params, "__actor_id__"),
            get_in(params, ["attribution", "actor_id"])
          ]) || "unknown"

        attrs = %{goal: goal}

        attrs =
          case Map.get(params, "summary") do
            s when is_binary(s) and s != "" -> Map.put(attrs, :summary, s)
            _ -> attrs
          end

        case Initiatives.create(attrs) do
          {:ok, initiative} ->
            :ok =
              Initiatives.append_history(initiative.id, %{
                type: "created",
                text: rationale,
                created_by: created_by,
                job_id: Map.get(params, "__job_id__")
              })

            Logger.info("[create_initiative] #{created_by} created #{initiative.id} (drafting)")

            Crane.Trace.open("standing_request", %{
              key: initiative.id,
              text: goal,
              written_by: created_by,
              job_id: Map.get(params, "__job_id__"),
              source: %{stream: "initiatives", type: "created", ref: initiative.id}
            })

            {:ok,
             %{
               initiative_id: initiative.id,
               status: "drafting",
               goal: goal,
               created_by: created_by,
               note:
                 "Initiative persisted in drafting status. It is acted on only after " <>
                   "review promotes it to active."
             }}

          {:error, reason} ->
            {:error, :execution, "initiative creation failed: #{inspect(reason)}"}
        end
    end
  end

  def execute(_),
    do: {:error, :schema, "missing required params: goal (string), rationale (string)"}

  defp first_present(values) do
    Enum.find(values, fn v -> is_binary(v) and String.trim(v) != "" end)
  end
end
