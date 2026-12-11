# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.DecomposeGate do
  @moduledoc """
  This module is a gate for model-drafted plan decompositions. It defines a behaviour with
  propose, fetch, and mark_enacted callbacks, and the implementation is selected by the
  :decompose_gate application key, defaulting to the Arbiter module. AutoApprove is a stub
  that approves every proposal and stores nothing. Arbiter files each draft as a
  plan_decompose governance pipeline with a quorum of one, routed to the principal named by
  the :decompose_arbiter key. It sends a best-effort attention notification, logging and
  ignoring push failures so the pipeline record still stands. fetch maps pipeline state to
  approved, rejected, or pending and decodes the stored draft, and mark_enacted asks the
  pipeline server to enact an approved record.
  """

  @type draft :: map()

  @callback propose(draft()) :: {:ok, map()} | {:error, term()}

  @callback fetch(String.t()) :: {:ok, map()} | {:error, term()}

  @callback mark_enacted(String.t() | nil) :: :ok | {:error, term()}

  @spec module() :: module()
  def module do
    Application.get_env(:crane, :decompose_gate, __MODULE__.Arbiter)
  end

  defmodule AutoApprove do
    @moduledoc false
    @behaviour Crane.Orchestrator.DecomposeGate

    @impl true
    def propose(_draft), do: {:ok, %{ref: nil, routed_to: "none", status: :approved}}

    @impl true
    def fetch(_ref), do: {:error, :no_record}

    @impl true
    def mark_enacted(_ref), do: :ok
  end

  defmodule Arbiter do
    @moduledoc false
    @behaviour Crane.Orchestrator.DecomposeGate

    require Logger

    alias Crane.Governance.{PipelineServer, Pipeline}

    @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}

    @impl true
    def propose(draft) do
      arbiter = arbiter()

      subject = %{
        "initiative_id" => draft["initiative_id"],
        "goal" => draft["goal"],
        "rationale" => draft["rationale"],
        "sub_goal_count" => length(draft["sub_goals"] || []),
        "draft_json" => Jason.encode!(draft)
      }

      case PipelineServer.propose(
             PipelineServer,
             :plan_decompose,
             subject,
             "orchestrator:decompose",
             threshold: @quorum_of_one,
             scope: %{
               descriptor: %{"arbiter" => arbiter},
               member?: fn a -> a == arbiter end
             }
           ) do
        {:ok, pipeline} ->
          notify(pipeline, arbiter)
          {:ok, %{ref: pipeline.id, routed_to: arbiter, status: :pending}}

        {:error, _} = err ->
          err
      end
    end

    @impl true
    def fetch(ref) when is_binary(ref) do
      case PipelineServer.get(ref) do
        %Pipeline{kind: :plan_decompose, status: status, subject: subject} ->
          with {:ok, draft} <- Jason.decode(subject["draft_json"] || "") do
            {:ok, %{status: map_status(status), draft: draft}}
          else
            _ -> {:error, :draft_unreadable}
          end

        %Pipeline{} ->
          {:error, :not_plan_decompose}

        nil ->
          {:error, :not_found}
      end
    end

    @impl true
    def mark_enacted(ref) when is_binary(ref) do
      case PipelineServer.enact(ref) do
        {:ok, _} -> :ok
        {:error, _} = err -> err
      end
    end

    @spec renotify(Pipeline.t()) :: :ok
    def renotify(%Pipeline{kind: :plan_decompose} = pipeline) do
      arbiter =
        case pipeline.scope do
          %{descriptor: %{"arbiter" => a}} when is_binary(a) -> a
          _ -> arbiter()
        end

      notify(pipeline, arbiter, "Reminder — still undecided. ")
    end

    defp arbiter,
      do: Application.get_env(:crane, :decompose_arbiter, Crane.Principals.responsible())

    defp map_status(:passed), do: :approved
    defp map_status(:rejected), do: :rejected
    defp map_status(_), do: :pending

    defp notify(pipeline, arbiter, prefix \\ "") do
      subject = pipeline.subject

      Crane.Attention.blocked(%{
        question:
          prefix <>
            "Plan-decompose proposal pipeline #{pipeline.id}: model-drafted plan " <>
            "(#{subject["sub_goal_count"]} sub-goals) for initiative " <>
            "#{subject["initiative_id"]} — goal: #{String.slice(subject["goal"] || "", 0, 200)}. " <>
            "Review the draft (GET /governance/pipelines, subject.draft_json). " <>
            Crane.Attention.decide_hint(pipeline.id, arbiter),
        context: %{
          pipeline_id: pipeline.id,
          initiative_id: subject["initiative_id"],
          sub_goal_count: subject["sub_goal_count"]
        },
        to: arbiter
      })

      :ok
    rescue
      e ->
        Logger.warning(
          "[decompose_gate] notification push failed (pipeline record stands): #{Exception.message(e)}"
        )

        :ok
    catch
      :exit, reason ->
        Logger.warning(
          "[decompose_gate] notification push failed (pipeline record stands): #{inspect(reason)}"
        )

        :ok
    end
  end
end
