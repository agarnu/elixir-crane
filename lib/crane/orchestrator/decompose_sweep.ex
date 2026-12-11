# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.DecomposeSweep do
  @moduledoc """
  Periodic sweep over plan_decompose governance pipelines. Each tick auto-enacts passed
  pipelines that have no enact stamp, re-notifies open pipelines overdue for recheck, and
  raises address board items for open pipelines past the backstop timeout. Enactment claims a
  pipeline before calling the enact step, so it runs at most once; a failed enact raises a
  high-priority item rather than retrying. Actions are recorded on the sweep event stream,
  which also supplies recent recheck history for deduplication.
  - tick/0 runs one sweep and returns counts of examined, enacted, rechecked, and escalated
    pipelines.
  - enact_candidates/1 selects passed plan_decompose pipelines without an enacted_at stamp.
  - recheck_candidates/3 selects overdue open pipelines not yet rechecked.
  - backstop_items_to_create/4 builds backstop items for overdue open pipelines, skipping
    pending source IDs.
  - recheck_hours/0 and backstop_timeout_hours/0 read :decompose_recheck_hours (default 6) and
    :decompose_backstop_timeout_hours (default 48) from the :crane app env.
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog
  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Orchestrator.{Decompose, DecomposeGate}

  @stream "orchestrator:decompose_sweep"
  @recheck_scan_limit 500

  @default_recheck_hours 6
  @default_backstop_timeout_hours 48

  @spec tick() :: %{
          required(:enacted | :rechecked | :escalated | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick do
    pipelines = Enum.filter(PipelineServer.list(), &(&1.kind == :plan_decompose))

    %{
      examined: length(pipelines),
      enacted: run_auto_enact(pipelines),
      rechecked: run_rechecks(pipelines),
      escalated: run_backstops(pipelines)
    }
  rescue
    e ->
      Logger.warning("[decompose_sweep] tick failed: #{Exception.message(e)}")
      %{enacted: 0, rechecked: 0, escalated: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[decompose_sweep] tick failed: #{inspect(reason)}")
      %{enacted: 0, rechecked: 0, escalated: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @spec enact_candidates([Pipeline.t()]) :: [Pipeline.t()]
  def enact_candidates(pipelines) do
    Enum.filter(pipelines, fn p ->
      p.kind == :plan_decompose and p.status == :passed and is_nil(p.enacted_at)
    end)
  end

  defp run_auto_enact(pipelines) do
    pipelines
    |> enact_candidates()
    |> Enum.count(&(claim_and_enact(&1) == :enacted))
  end

  defp claim_and_enact(pipeline) do
    case DecomposeGate.module().mark_enacted(pipeline.id) do
      :ok ->
        case Decompose.enact(pipeline.id) do
          {:ok, %{id: plan_id}} ->
            emit("plan_decompose_auto_enacted", %{
              "ref" => pipeline.id,
              "initiative_id" => pipeline.subject["initiative_id"],
              "plan_id" => plan_id
            })

            :enacted

          {:ok, :observed, _info} ->
            emit("plan_decompose_auto_enacted", %{
              "ref" => pipeline.id,
              "initiative_id" => pipeline.subject["initiative_id"],
              "mode" => "observe"
            })

            :enacted

          {:error, reason} ->
            Logger.warning(
              "[decompose_sweep] auto-enact failed for #{pipeline.id} after claim: #{inspect(reason)}"
            )

            emit("plan_decompose_auto_enact_failed", %{
              "ref" => pipeline.id,
              "initiative_id" => pipeline.subject["initiative_id"],
              "reason" => inspect(reason)
            })

            raise_enact_failed_item(pipeline, reason)

            :failed
        end

      {:error, _reason} ->
        :skipped
    end
  end

  @spec recheck_candidates([Pipeline.t()], MapSet.t(), number()) :: [Pipeline.t()]
  def recheck_candidates(pipelines, already_rechecked, recheck_hours) do
    pipelines
    |> Enum.filter(fn p ->
      p.kind == :plan_decompose and p.status == :open and
        overdue?(p, recheck_hours) and
        not MapSet.member?(already_rechecked, p.id)
    end)
  end

  @spec rechecked_refs() :: MapSet.t()
  def rechecked_refs do
    @stream
    |> EventLog.recent(@recheck_scan_limit)
    |> Enum.filter(&(&1.type == "plan_decompose_recheck"))
    |> Enum.map(& &1.payload["ref"])
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp run_rechecks(pipelines) do
    already = rechecked_refs()

    pipelines
    |> recheck_candidates(already, recheck_hours())
    |> Enum.count(fn p ->
      DecomposeGate.Arbiter.renotify(p)

      emit("plan_decompose_recheck", %{
        "ref" => p.id,
        "initiative_id" => p.subject["initiative_id"],
        "proposed_at" => p.proposed_at
      })

      true
    end)
  end

  @spec backstop_source_id(String.t()) :: String.t()
  def backstop_source_id(pipeline_id), do: "decompose-backstop:#{pipeline_id}"

  @spec enact_failed_source_id(String.t()) :: String.t()
  def enact_failed_source_id(pipeline_id), do: "decompose-auto-enact-failed:#{pipeline_id}"

  @spec backstop_attrs(Pipeline.t()) :: map()
  def backstop_attrs(pipeline) do
    subject = pipeline.subject

    %{
      "title" =>
        "Plan decomposition awaiting review: #{String.slice(to_string(subject["initiative_id"]), 0, 80)}",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => backstop_source_id(pipeline.id),
      "context" =>
        "An LLM-drafted plan DAG (#{subject["sub_goal_count"]} sub-goals) for initiative " <>
          "#{subject["initiative_id"]} has been awaiting arbitration since " <>
          "#{subject_proposed_at(pipeline)} (pipeline #{pipeline.id}) and was re-notified " <>
          "at the recheck mark with no verdict. Goal: " <>
          "#{String.slice(to_string(subject["goal"]), 0, 200)}",
      "next_step" =>
        "Review the draft (GET /governance/pipelines, subject.draft_json) and decide, or " <>
          "prompt the arbiter: POST /governance/pipelines/#{pipeline.id}/position " <>
          "{\"actor\": \"engineer\"|\"operator\", \"stance\": \"assent\"|\"dissent\"}.",
      "tags" => ["crane", "governance", "decompose", "orchestrator"]
    }
  end

  @spec enact_failed_attrs(Pipeline.t(), term()) :: map()
  def enact_failed_attrs(pipeline, reason) do
    subject = pipeline.subject

    %{
      "title" => "Auto-enact failed: #{String.slice(to_string(subject["initiative_id"]), 0, 80)}",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "high",
      "source_id" => enact_failed_source_id(pipeline.id),
      "context" =>
        "Pipeline #{pipeline.id} for initiative #{subject["initiative_id"]} was assented " <>
          "and the sweep claimed it (mark_enacted), but Decompose.enact/1 then failed: " <>
          "#{inspect(reason)}. The one-shot enact stamp is spent — this decomposition " <>
          "will not be retried automatically.",
      "next_step" =>
        "Check the plan_decompose_auto_enact_failed event on the " <>
          "orchestrator:decompose_sweep stream for the failure reason. " <>
          "Review the pipeline: GET /governance/pipelines/#{pipeline.id}. " <>
          "If the decomposition should proceed, re-propose it manually.",
      "tags" => ["crane", "governance", "decompose", "orchestrator", "auto-enact-failed"]
    }
  end

  @spec backstop_items_to_create([Pipeline.t()], [map()], number(), (Pipeline.t() -> map())) ::
          [map()]
  def backstop_items_to_create(
        pipelines,
        pending_items,
        backstop_timeout_hours,
        stamp \\ fn _ -> %{} end
      ) do
    pending_source_ids =
      pending_items
      |> Enum.map(&Map.get(&1, "source_id"))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    pipelines
    |> Enum.filter(fn p ->
      p.kind == :plan_decompose and p.status == :open and
        overdue?(p, backstop_timeout_hours)
    end)
    |> Enum.map(&Map.merge(backstop_attrs(&1), stamp.(&1)))
    |> Enum.reject(&MapSet.member?(pending_source_ids, &1["source_id"]))
  end

  defp provenance_stamp(pipeline) do
    Crane.Planes.provenance_stamp(pipeline.subject["initiative_id"])
  end

  defp run_backstops(pipelines) do
    pending_items = AddressBoard.all_pending()

    pipelines
    |> backstop_items_to_create(pending_items, backstop_timeout_hours(), &provenance_stamp/1)
    |> Enum.count(fn attrs ->
      case AddressBoard.create(attrs) do
        {:ok, _item} ->
          emit("plan_decompose_backstop", %{"source_id" => attrs["source_id"]})
          true

        {:error, reason} ->
          Logger.warning(
            "[decompose_sweep] AddressBoard.create failed for #{attrs["source_id"]}: #{inspect(reason)}"
          )

          false
      end
    end)
  end

  defp raise_enact_failed_item(pipeline, reason) do
    source_id = enact_failed_source_id(pipeline.id)
    pending = AddressBoard.all_pending()

    unless Enum.any?(pending, &(&1["source_id"] == source_id)) do
      attrs = Map.merge(enact_failed_attrs(pipeline, reason), provenance_stamp(pipeline))

      case AddressBoard.create(attrs) do
        {:ok, _item} ->
          :ok

        {:error, create_reason} ->
          Logger.warning(
            "[decompose_sweep] AddressBoard.create failed for #{source_id}: #{inspect(create_reason)}"
          )
      end
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec recheck_hours() :: number()
  def recheck_hours do
    Application.get_env(:crane, :decompose_recheck_hours, @default_recheck_hours)
  end

  @spec backstop_timeout_hours() :: number()
  def backstop_timeout_hours do
    Application.get_env(
      :crane,
      :decompose_backstop_timeout_hours,
      @default_backstop_timeout_hours
    )
  end

  defp overdue?(%{proposed_at: at}, hours) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, proposed_at, _offset} ->
        DateTime.diff(DateTime.utc_now(), proposed_at, :second) >= hours * 3600

      _ ->
        false
    end
  end

  defp overdue?(_pipeline, _hours), do: false

  defp subject_proposed_at(%{proposed_at: at}) when is_binary(at), do: at
  defp subject_proposed_at(_), do: "an unknown time"

  defp emit(type, payload) do
    EventLog.append(@stream, type, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
