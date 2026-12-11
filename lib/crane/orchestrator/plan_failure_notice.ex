# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.PlanFailureNotice do
  @moduledoc """
  Builds and posts the notice that tells the user a plan has stopped, listing the steps that
  failed, the steps that never ran, and the steps that finished. The notice is an
  address-board item with role user and high priority. Its source id is derived from the plan
  id, so posting the same plan again returns the existing item instead of creating a
  duplicate. The module composes the title, the context text, and the reply options, clipping
  long goals and failure reasons to fixed limits. Initiative and provenance-stamp lookups can
  be replaced through options, and any exception or exit from them is recorded and treated as
  missing. Posting errors are returned as tuples rather than raised.
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.Orchestrator.{Plan, SubGoal}

  @goal_max 300
  @reason_max 400
  @title_goal_max 90

  @spec source_id(Plan.t()) :: String.t()
  def source_id(%Plan{id: plan_id}), do: "plan-failed:#{plan_id}"

  @spec post(Plan.t(), String.t() | nil, keyword()) ::
          {:ok, String.t(), :created | :existing} | {:error, term()}
  def post(%Plan{} = plan, reason, opts \\ []) do
    all_fn = Keyword.get(opts, :all_fn, &AddressBoard.all/0)
    create_fn = Keyword.get(opts, :create_fn, &AddressBoard.create/1)
    initiative_fn = Keyword.get(opts, :initiative_fn, &Crane.Initiatives.get/1)
    planes_fn = Keyword.get(opts, :planes_fn, &Crane.Planes.provenance_stamp/1)
    source_id = source_id(plan)

    case Enum.find(all_fn.(), &(&1["source_id"] == source_id)) do
      %{"id" => id} ->
        {:ok, id, :existing}

      nil ->
        attrs =
          plan
          |> attrs(initiative(initiative_fn, plan.initiative_id), reason)
          |> Map.merge(stamp(planes_fn, plan.initiative_id))

        case create_fn.(attrs) do
          {:ok, %{"id" => id}} -> {:ok, id, :created}
          {:error, why} -> {:error, why}
          other -> {:error, {:unexpected, other}}
        end
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    kind, why -> {:error, {kind, inspect(why, limit: 8)}}
  end

  @spec attrs(Plan.t(), map() | nil, String.t() | nil) :: map()
  def attrs(%Plan{} = plan, initiative, reason) do
    nodes = plan.sub_goals |> Map.values() |> Enum.sort_by(& &1.id)
    completed = Enum.filter(nodes, &(&1.status == :completed))
    failed = Enum.filter(nodes, &(&1.status == :failed))
    not_run = Enum.reject(nodes, &(&1.status in [:completed, :failed]))
    asked = asked(initiative)

    %{
      "title" => "Plan failed: #{title_subject(asked, plan.initiative_id)}",
      "role" => "user",
      "kind" => "plan_failed",
      "from" => "orchestrator:engine",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "source_id" => source_id(plan),
      "initiative_id" => plan.initiative_id,
      "plan_id" => plan.id,
      "failed" => Enum.map(failed, & &1.id),
      "not_run" => Enum.map(not_run, & &1.id),
      "context" =>
        [
          "A plan crane was running has stopped: nothing in it can still run, and #{plural(length(failed), "step")} failed.",
          "What was asked: #{asked_line(asked, plan.initiative_id)}",
          "Plan: #{plan.id} (version #{plan.version}). " <>
            "#{length(completed)} of #{length(nodes)} steps finished, #{length(failed)} failed, " <>
            "#{length(not_run)} never ran.",
          failed_block(failed),
          not_run_block(not_run, plan.sub_goals),
          completed_block(completed),
          "Engine's record: #{reason || "not recorded"} " <>
            "(the plan_failed row on the orchestrator:engine stream, beside this plan's other rows)."
        ]
        |> Enum.reject(&is_nil/1)
        |> Enum.join("\n\n"),
      "next_step" => next_step(completed),
      "tags" => ["crane", "orchestrator", "plan_failed"]
    }
  end

  defp failed_block([]), do: nil

  defp failed_block(failed) do
    lines =
      Enum.map(failed, fn %SubGoal{} = sg ->
        "• #{sg.id} — #{clip(sg.goal, @goal_max)}\n  Why it failed: #{clip(failure_reason(sg), @reason_max)}"
      end)

    Enum.join(["Failed:" | lines], "\n")
  end

  defp not_run_block([], _sgs), do: nil

  defp not_run_block(not_run, sgs) do
    lines =
      Enum.map(not_run, fn %SubGoal{} = sg ->
        "• #{sg.id} — #{clip(sg.goal, @goal_max)}\n  #{waiting_on(sg, sgs)}"
      end)

    Enum.join(["Never ran:" | lines], "\n")
  end

  defp completed_block([]), do: "Finished: none, so there is no partial result."

  defp completed_block(completed),
    do: "Finished (their results are kept): #{Enum.map_join(completed, ", ", & &1.id)}."

  defp waiting_on(%SubGoal{depends_on: deps}, sgs) do
    unmet =
      deps
      |> List.wrap()
      |> Enum.reject(fn dep -> match?(%SubGoal{status: :completed}, Map.get(sgs, dep)) end)

    case unmet do
      [] ->
        "Waiting on: nothing recorded (it was not dispatched before the plan stopped)."

      ids ->
        "Waiting on: #{Enum.map_join(ids, ", ", &"#{&1} (#{status_word(Map.get(sgs, &1))})")}."
    end
  end

  defp status_word(%SubGoal{status: :failed}), do: "failed"
  defp status_word(%SubGoal{status: :blocked}), do: "never ran"
  defp status_word(%SubGoal{status: st}), do: to_string(st)
  defp status_word(nil), do: "not in the plan"

  defp failure_reason(%SubGoal{result: %{error: e}}) when is_binary(e) and e != "", do: e
  defp failure_reason(%SubGoal{result: %{"error" => e}}) when is_binary(e) and e != "", do: e
  defp failure_reason(%SubGoal{result: %{error: e}}) when not is_nil(e), do: inspect(e, limit: 20)
  defp failure_reason(_), do: "not recorded"

  defp next_step(completed) do
    partial =
      case completed do
        [] ->
          "3. Accept the partial result: not available, since no step finished."

        [_] ->
          "3. Accept the partial result: the finished step keeps its output. Say that is enough."

        _ ->
          "3. Accept the partial result: the #{length(completed)} finished steps keep their output. Say that is enough."
      end

    [
      "Your options (reply to Engineer):",
      "1. Reorient: restate or narrow the request, and crane plans it again.",
      "2. Supply what was missing: if a step failed for lack of something only you have (a file, access, a decision; see the reasons above), provide it and ask for a retry.",
      partial,
      "4. Name a gap: if crane lacked a capability, say which. It goes to the gap pipeline.",
      "5. Let it drop: close this item. Nothing more runs for this plan."
    ]
    |> Enum.join("\n")
  end

  defp asked(%{goal: goal}) when is_binary(goal) and goal != "", do: goal
  defp asked(%{"goal" => goal}) when is_binary(goal) and goal != "", do: goal
  defp asked(_), do: nil

  defp asked_line(nil, initiative_id),
    do:
      "not recorded (no goal on file for initiative #{initiative_id})#{probe_note(initiative_id)}."

  defp asked_line(goal, initiative_id),
    do: "“#{clip(goal, @goal_max)}” (initiative #{initiative_id})#{probe_note(initiative_id)}."

  defp probe_note("probe-" <> _), do: ". This is a test probe, not a live task"
  defp probe_note(_), do: ""

  defp title_subject(nil, initiative_id), do: initiative_id

  defp title_subject(goal, _initiative_id) do
    line = goal |> String.split("\n", parts: 2) |> hd() |> String.trim()

    if String.length(line) > @title_goal_max,
      do: String.slice(line, 0, @title_goal_max - 1) <> "…",
      else: line
  end

  defp clip(nil, _max), do: "not recorded"

  defp clip(text, max) when is_binary(text) do
    text = String.trim(text)

    if String.length(text) > max,
      do:
        String.slice(text, 0, max) <>
          "… [clipped at #{max} characters; full text on the orchestrator:engine rows]",
      else: text
  end

  defp clip(other, max), do: clip(inspect(other, limit: 20), max)

  defp plural(1, word), do: "1 #{word}"
  defp plural(n, word), do: "#{n} #{word}s"

  defp initiative(fun, id) do
    fun.(id)
  rescue
    e ->
      Crane.FailSoft.record("plan_failure_notice.initiative", e)
      nil
  catch
    :exit, why ->
      Crane.FailSoft.record("plan_failure_notice.initiative", {:exit, why})
      nil
  end

  defp stamp(fun, id) do
    case fun.(id) do
      %{} = m -> m
      _ -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("plan_failure_notice.stamp", e)
      %{}
  catch
    :exit, why ->
      Crane.FailSoft.record("plan_failure_notice.stamp", {:exit, why})
      %{}
  end
end
