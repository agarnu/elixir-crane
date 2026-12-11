# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.Plan do
  @moduledoc """
  Holds the state of a plan: sub-goals keyed by id, an execution order derived from their
  dependencies, and a plan status that moves from drafting to active and then to completed,
  failed, blocked, or abandoned. Each sub-goal transition (dispatch, completion, failure,
  stall, suspension, resume) returns the updated plan along with its consequence for the rest
  of the plan. A failure marks pending or ready dependents as blocked. Sub-goals can be
  discovered only while the plan is active, and their dependencies must already exist. The
  module also reports progress and unmet gaps, provides dependency and sibling context for a
  sub-goal, and converts to and from plain maps.
  - new/3 creates a drafting plan
  - activate/1 requires at least one sub-goal
  - ready_sub_goals/1 lists ready sub-goals by priority
  - mark_dispatched/3, mark_completed/3, and mark_failed/3 advance a sub-goal
  """

  alias Crane.Orchestrator.SubGoal

  @type status :: :drafting | :active | :completed | :failed | :blocked | :abandoned
  @live_statuses [:pending, :ready, :dispatched, :suspended, :stalled]

  @type t :: %__MODULE__{
          id: String.t(),
          initiative_id: String.t(),
          status: status(),
          sub_goals: %{String.t() => SubGoal.t()},
          execution_order: [String.t()],
          created_at: DateTime.t(),
          updated_at: DateTime.t(),
          version: non_neg_integer(),
          replan_count: non_neg_integer(),
          discovery_count: non_neg_integer(),
          metadata: map()
        }

  defstruct [
    :id,
    :initiative_id,
    status: :drafting,
    sub_goals: %{},
    execution_order: [],
    created_at: nil,
    updated_at: nil,
    version: 1,
    replan_count: 0,
    discovery_count: 0,
    metadata: %{}
  ]

  @spec new(String.t(), String.t(), keyword()) :: t()
  def new(plan_id, initiative_id, opts \\ []) do
    now = DateTime.utc_now()

    %__MODULE__{
      id: plan_id,
      initiative_id: initiative_id,
      status: :drafting,
      created_at: now,
      updated_at: now,
      metadata: Keyword.get(opts, :metadata, %{})
    }
  end

  @spec add_sub_goal(t(), SubGoal.t()) :: {:ok, t()} | {:error, :duplicate_id}
  def add_sub_goal(%__MODULE__{sub_goals: sgs} = plan, %SubGoal{} = sg) do
    if Map.has_key?(sgs, sg.id) do
      {:error, :duplicate_id}
    else
      updated = %{plan | sub_goals: Map.put(sgs, sg.id, sg), updated_at: DateTime.utc_now()}
      {:ok, recompute_order(updated)}
    end
  end

  @spec discover_sub_goal(t(), SubGoal.t()) ::
          {:ok, t()} | {:error, :not_active | :duplicate_id | :unknown_dependency}
  def discover_sub_goal(%__MODULE__{status: :active, sub_goals: sgs} = plan, %SubGoal{} = sg) do
    cond do
      Map.has_key?(sgs, sg.id) ->
        {:error, :duplicate_id}

      Enum.any?(sg.depends_on, &(not Map.has_key?(sgs, &1))) ->
        {:error, :unknown_dependency}

      true ->
        updated = %{
          plan
          | sub_goals: Map.put(sgs, sg.id, sg),
            discovery_count: plan.discovery_count + 1,
            updated_at: DateTime.utc_now()
        }

        {:ok, updated |> recompute_order() |> propagate_readiness()}
    end
  end

  def discover_sub_goal(%__MODULE__{}, %SubGoal{}), do: {:error, :not_active}

  @spec activate(t()) :: {:ok, t()} | {:error, :not_drafting | :no_sub_goals}
  def activate(%__MODULE__{status: :drafting, sub_goals: sgs} = plan) do
    if map_size(sgs) == 0 do
      {:error, :no_sub_goals}
    else
      updated = %{plan | status: :active, updated_at: DateTime.utc_now()}
      {:ok, propagate_readiness(updated)}
    end
  end

  def activate(_), do: {:error, :not_drafting}

  @spec ready_sub_goals(t()) :: [SubGoal.t()]
  def ready_sub_goals(%__MODULE__{sub_goals: sgs}) do
    sgs
    |> Map.values()
    |> Enum.filter(&(&1.status == :ready))
    |> Enum.sort_by(& &1.priority, :desc)
  end

  @spec mark_dispatched(t(), String.t(), String.t()) ::
          {:ok, t()} | {:error, :not_found | :not_ready}
  def mark_dispatched(%__MODULE__{sub_goals: sgs} = plan, sub_goal_id, job_id) do
    case Map.get(sgs, sub_goal_id) do
      nil ->
        {:error, :not_found}

      %SubGoal{status: :ready} = sg ->
        updated_sg = %{
          sg
          | status: :dispatched,
            job_id: job_id,
            dispatched_at: DateTime.utc_now()
        }

        updated_plan = %{
          plan
          | sub_goals: Map.put(sgs, sub_goal_id, updated_sg),
            updated_at: DateTime.utc_now()
        }

        {:ok, updated_plan}

      _ ->
        {:error, :not_ready}
    end
  end

  @spec mark_completed(t(), String.t(), map()) ::
          {:ok, t()} | {:error, :not_found | :not_dispatched}
  def mark_completed(%__MODULE__{sub_goals: sgs} = plan, sub_goal_id, result \\ %{}) do
    case Map.get(sgs, sub_goal_id) do
      nil ->
        {:error, :not_found}

      %SubGoal{status: :dispatched} = sg ->
        updated_sg = %{sg | status: :completed, result: result, completed_at: DateTime.utc_now()}

        updated_plan = %{
          plan
          | sub_goals: Map.put(sgs, sub_goal_id, updated_sg),
            updated_at: DateTime.utc_now()
        }

        plan_with_readiness = propagate_readiness(updated_plan)
        {:ok, maybe_complete_plan(plan_with_readiness)}

      _ ->
        {:error, :not_dispatched}
    end
  end

  @spec mark_failed(t(), String.t(), String.t()) ::
          {:ok, t(), :continue | :blocked | :failed} | {:error, :not_found}
  def mark_failed(%__MODULE__{sub_goals: sgs} = plan, sub_goal_id, reason) do
    case Map.get(sgs, sub_goal_id) do
      nil ->
        {:error, :not_found}

      sg ->
        updated_sg = %{
          sg
          | status: :failed,
            result: %{error: reason},
            completed_at: DateTime.utc_now()
        }

        updated_plan = %{
          plan
          | sub_goals: Map.put(sgs, sub_goal_id, updated_sg),
            updated_at: DateTime.utc_now()
        }

        dependents = find_dependents(updated_plan, sub_goal_id)

        blocked_dependents =
          Enum.filter(dependents, fn dep_id ->
            dep = Map.get(updated_plan.sub_goals, dep_id)
            dep && dep.status in [:pending, :ready]
          end)

        plan_with_blocks =
          Enum.reduce(blocked_dependents, updated_plan, fn dep_id, acc ->
            dep = Map.get(acc.sub_goals, dep_id)
            blocked_dep = %{dep | status: :blocked}
            %{acc | sub_goals: Map.put(acc.sub_goals, dep_id, blocked_dep)}
          end)

        all_remaining = live_nodes(plan_with_blocks)

        signal =
          cond do
            Enum.empty?(all_remaining) and has_any_failed?(plan_with_blocks) ->
              :failed

            length(blocked_dependents) > 0 ->
              :blocked

            true ->
              :continue
          end

        final_plan =
          if signal == :failed do
            %{plan_with_blocks | status: :failed}
          else
            plan_with_blocks
          end

        {:ok, final_plan, signal}
    end
  end

  @spec mark_stalled(t(), String.t(), map()) ::
          {:ok, t(), :continue | :blocked} | {:error, :not_found}
  def mark_stalled(%__MODULE__{sub_goals: sgs} = plan, sub_goal_id, result) when is_map(result) do
    case Map.get(sgs, sub_goal_id) do
      nil ->
        {:error, :not_found}

      sg ->
        updated_sg = %{sg | status: :stalled, result: result}

        updated_plan = %{
          plan
          | sub_goals: Map.put(sgs, sub_goal_id, updated_sg),
            updated_at: DateTime.utc_now()
        }

        blocked_dependents =
          updated_plan
          |> find_dependents(sub_goal_id)
          |> Enum.filter(fn dep_id ->
            dep = Map.get(updated_plan.sub_goals, dep_id)
            dep && dep.status in [:pending, :ready]
          end)

        plan_with_blocks =
          Enum.reduce(blocked_dependents, updated_plan, fn dep_id, acc ->
            dep = Map.get(acc.sub_goals, dep_id)
            %{acc | sub_goals: Map.put(acc.sub_goals, dep_id, %{dep | status: :blocked})}
          end)

        {:ok, plan_with_blocks, if(blocked_dependents == [], do: :continue, else: :blocked)}
    end
  end

  @spec release_stalled(t(), SubGoal.t()) :: {:ok, t()} | {:error, :not_stalled}
  def release_stalled(%__MODULE__{sub_goals: sgs} = plan, %SubGoal{id: id} = released) do
    case Map.get(sgs, id) do
      %SubGoal{status: :stalled} ->
        updated = %{
          plan
          | sub_goals: Map.put(sgs, id, %{released | status: :ready}),
            updated_at: DateTime.utc_now()
        }

        unblocked =
          updated
          |> find_dependents(id)
          |> Enum.reduce(updated, fn dep_id, acc ->
            case Map.get(acc.sub_goals, dep_id) do
              %SubGoal{status: :blocked} = dep ->
                %{acc | sub_goals: Map.put(acc.sub_goals, dep_id, %{dep | status: :pending})}

              _ ->
                acc
            end
          end)

        {:ok, unblocked}

      _ ->
        {:error, :not_stalled}
    end
  end

  @spec accept_stalled(t(), String.t(), map()) :: {:ok, t()} | {:error, :not_stalled}
  def accept_stalled(%__MODULE__{sub_goals: sgs} = plan, id, result) when is_map(result) do
    case Map.get(sgs, id) do
      %SubGoal{status: :stalled} = sg ->
        completed = %{sg | status: :completed, result: result, completed_at: DateTime.utc_now()}
        updated = %{plan | sub_goals: Map.put(sgs, id, completed), updated_at: DateTime.utc_now()}

        unblocked =
          updated
          |> find_dependents(id)
          |> Enum.reduce(updated, fn dep_id, acc ->
            case Map.get(acc.sub_goals, dep_id) do
              %SubGoal{status: :blocked} = dep ->
                %{acc | sub_goals: Map.put(acc.sub_goals, dep_id, %{dep | status: :pending})}

              _ ->
                acc
            end
          end)

        {:ok, unblocked |> propagate_readiness() |> maybe_complete_plan()}

      _ ->
        {:error, :not_stalled}
    end
  end

  @spec insert_remainder(t(), String.t(), SubGoal.t()) ::
          {:ok, t()} | {:error, :not_active | :not_found | :not_dispatched | :duplicate_id}
  def insert_remainder(
        %__MODULE__{status: :active, sub_goals: sgs} = plan,
        original_id,
        %SubGoal{} = remainder
      ) do
    cond do
      Map.has_key?(sgs, remainder.id) ->
        {:error, :duplicate_id}

      not Map.has_key?(sgs, original_id) ->
        {:error, :not_found}

      Map.get(sgs, original_id).status != :dispatched ->
        {:error, :not_dispatched}

      true ->
        node = %{remainder | depends_on: [original_id], status: :pending}

        rewired =
          Map.new(sgs, fn {id, sg} ->
            if original_id in sg.depends_on and remainder.id not in sg.depends_on,
              do: {id, %{sg | depends_on: sg.depends_on ++ [remainder.id]}},
              else: {id, sg}
          end)

        updated = %{
          plan
          | sub_goals: Map.put(rewired, node.id, node),
            discovery_count: plan.discovery_count + 1,
            updated_at: DateTime.utc_now()
        }

        {:ok, recompute_order(updated)}
    end
  end

  def insert_remainder(%__MODULE__{}, _original_id, %SubGoal{}), do: {:error, :not_active}

  @spec suspend(t(), String.t(), map(), map()) ::
          {:ok, t(), :continue | :blocked} | {:error, :not_found | :not_parkable}
  def suspend(%__MODULE__{sub_goals: sgs} = plan, sub_goal_id, gap, result \\ %{})
      when is_map(gap) and is_map(result) do
    case Map.get(sgs, sub_goal_id) do
      nil ->
        {:error, :not_found}

      %SubGoal{status: st} = sg when st in [:dispatched, :stalled, :pending, :ready] ->
        rev = revision_of(sg)

        gap =
          gap
          |> Map.new(fn {k, v} -> {to_string(k), v} end)
          |> Map.put_new("since_round", Map.get(rev, "round") || Map.get(rev, :round) || 0)
          |> Map.put_new("at", DateTime.to_iso8601(DateTime.utc_now()))

        rev = Map.put(rev, :gap, gap)

        updated_sg = %{
          sg
          | status: :suspended,
            result: result,
            metadata: Map.put(sg.metadata || %{}, :revision, rev)
        }

        updated_plan = %{
          plan
          | sub_goals: Map.put(sgs, sub_goal_id, updated_sg),
            updated_at: DateTime.utc_now()
        }

        blocked_dependents =
          updated_plan
          |> find_dependents(sub_goal_id)
          |> Enum.filter(fn dep_id ->
            dep = Map.get(updated_plan.sub_goals, dep_id)
            dep && dep.status in [:pending, :ready]
          end)

        plan_with_blocks =
          Enum.reduce(blocked_dependents, updated_plan, fn dep_id, acc ->
            dep = Map.get(acc.sub_goals, dep_id)
            %{acc | sub_goals: Map.put(acc.sub_goals, dep_id, %{dep | status: :blocked})}
          end)

        any_blocked? =
          plan_with_blocks
          |> find_dependents(sub_goal_id)
          |> Enum.any?(&(Map.get(plan_with_blocks.sub_goals, &1).status == :blocked))

        {:ok, plan_with_blocks, if(any_blocked?, do: :blocked, else: :continue)}

      _ ->
        {:error, :not_parkable}
    end
  end

  @spec close_gap(t(), String.t(), String.t()) :: {:ok, t()} | {:error, atom()}
  def close_gap(%__MODULE__{sub_goals: sgs} = plan, sub_goal_id, closed_by)
      when is_binary(closed_by) do
    case Map.get(sgs, sub_goal_id) do
      nil ->
        {:error, :not_found}

      %SubGoal{status: :suspended} = sg ->
        rev = revision_of(sg)
        gap = Map.get(rev, :gap) || Map.get(rev, "gap")

        rev =
          rev
          |> Map.delete(:gap)
          |> Map.delete("gap")
          |> Map.put(:last_gap, gap && Map.put(gap, "closed_by", closed_by))
          |> Map.put(:last, %{
            action: "gap_closed",
            reason: closed_by,
            at: DateTime.to_iso8601(DateTime.utc_now())
          })

        updated_sg = %{sg | metadata: Map.put(sg.metadata || %{}, :revision, rev)}

        {:ok,
         %{
           plan
           | sub_goals: Map.put(sgs, sub_goal_id, updated_sg),
             updated_at: DateTime.utc_now()
         }}

      _ ->
        {:error, :not_suspended}
    end
  end

  @spec resume(t(), String.t(), keyword()) :: {:ok, t()} | {:error, :not_found | :not_suspended}
  def resume(%__MODULE__{sub_goals: sgs} = plan, sub_goal_id, opts \\ []) do
    case Map.get(sgs, sub_goal_id) do
      nil ->
        {:error, :not_found}

      %SubGoal{status: :suspended} = sg ->
        rev = revision_of(sg)
        gap = Map.get(rev, :gap) || Map.get(rev, "gap")

        rev =
          rev
          |> Map.delete(:gap)
          |> Map.delete("gap")
          |> Map.put(:round, (Map.get(rev, :round) || Map.get(rev, "round") || 0) + 1)
          |> Map.put(
            :last_gap,
            gap && Map.put(gap, "closed_by", Keyword.get(opts, :closed_by, "unstated"))
          )
          |> Map.put(:last, %{
            action: "resume",
            reason: Keyword.get(opts, :closed_by, "unstated"),
            at: DateTime.to_iso8601(DateTime.utc_now())
          })

        resumed = SubGoal.prepare_retry(sg)

        resumed = %{
          resumed
          | actor_id: Keyword.get(opts, :actor_id, sg.actor_id),
            goal: Keyword.get(opts, :goal, sg.goal),
            metadata: Map.put(resumed.metadata || %{}, :revision, rev)
        }

        updated = %{
          plan
          | sub_goals: Map.put(sgs, sub_goal_id, resumed),
            updated_at: DateTime.utc_now()
        }

        unblocked =
          updated
          |> find_dependents(sub_goal_id)
          |> Enum.reduce(updated, fn dep_id, acc ->
            case Map.get(acc.sub_goals, dep_id) do
              %SubGoal{status: :blocked} = dep ->
                %{acc | sub_goals: Map.put(acc.sub_goals, dep_id, %{dep | status: :pending})}

              _ ->
                acc
            end
          end)

        {:ok, unblocked}

      _ ->
        {:error, :not_suspended}
    end
  end

  @spec decompose_stalled(t(), String.t(), [SubGoal.t()], map()) ::
          {:ok, t()} | {:error, :not_active | :not_stalled | :no_pieces | :duplicate_id}
  def decompose_stalled(
        %__MODULE__{status: :active, sub_goals: sgs} = plan,
        sub_goal_id,
        pieces,
        result
      )
      when is_list(pieces) and is_map(result) do
    cond do
      pieces == [] ->
        {:error, :no_pieces}

      Enum.any?(pieces, &Map.has_key?(sgs, &1.id)) ->
        {:error, :duplicate_id}

      true ->
        case Map.get(sgs, sub_goal_id) do
          %SubGoal{status: :stalled} = sg ->
            {chained, _prev} =
              Enum.map_reduce(pieces, sg.depends_on, fn piece, prev ->
                deps = if is_list(prev), do: prev, else: [prev]
                node = %{piece | depends_on: deps, status: :pending}
                {node, piece.id}
              end)

            last_id = List.last(chained).id

            rewired =
              Map.new(sgs, fn {id, dep} ->
                if sub_goal_id in dep.depends_on and last_id not in dep.depends_on,
                  do: {id, %{dep | depends_on: dep.depends_on ++ [last_id]}},
                  else: {id, dep}
              end)

            closed = %{sg | status: :completed, result: result, completed_at: DateTime.utc_now()}

            with_pieces =
              Enum.reduce(chained, Map.put(rewired, sub_goal_id, closed), &Map.put(&2, &1.id, &1))

            unblocked =
              Map.new(with_pieces, fn {id, dep} ->
                if dep.status == :blocked and sub_goal_id in dep.depends_on,
                  do: {id, %{dep | status: :pending}},
                  else: {id, dep}
              end)

            updated = %{
              plan
              | sub_goals: unblocked,
                discovery_count: plan.discovery_count + length(chained),
                updated_at: DateTime.utc_now()
            }

            {:ok, updated |> recompute_order() |> propagate_readiness()}

          _ ->
            {:error, :not_stalled}
        end
    end
  end

  def decompose_stalled(%__MODULE__{}, _id, _pieces, _result), do: {:error, :not_active}

  @spec unmet(t()) :: [map()]
  def unmet(%__MODULE__{sub_goals: sgs}) do
    sgs
    |> Map.values()
    |> Enum.filter(&(&1.status == :suspended))
    |> Enum.map(fn sg -> {gap_of(sg), sg.id} end)
    |> Enum.reject(fn {gap, _} -> gap == nil end)
    |> Enum.group_by(fn {gap, _} -> {gap["kind"], gap["name"] || gap["text"]} end)
    |> Enum.map(fn {{kind, what}, entries} ->
      gaps = Enum.map(entries, &elem(&1, 0))

      %{
        "kind" => kind,
        if(kind == "condition", do: "text", else: "name") => what,
        "since_round" => gaps |> Enum.map(&(&1["since_round"] || 0)) |> Enum.min(),
        "nodes" => entries |> Enum.map(&elem(&1, 1)) |> Enum.sort()
      }
    end)
    |> Enum.sort_by(& &1["nodes"])
  end

  @spec gap_of(SubGoal.t()) :: map() | nil
  def gap_of(%SubGoal{} = sg) do
    rev = revision_of(sg)

    case Map.get(rev, :gap) || Map.get(rev, "gap") do
      %{} = gap -> Map.new(gap, fn {k, v} -> {to_string(k), v} end)
      _ -> nil
    end
  end

  defp revision_of(%SubGoal{metadata: meta}) do
    case Map.get(meta || %{}, :revision) || Map.get(meta || %{}, "revision") do
      %{} = rev -> rev
      _ -> %{}
    end
  end

  @spec replan(t()) :: {:ok, t()}
  def replan(%__MODULE__{} = plan) do
    reset_sgs =
      Map.new(plan.sub_goals, fn {id, sg} ->
        if sg.status in [:failed, :blocked] do
          {id,
           %{
             sg
             | status: :pending,
               result: nil,
               job_id: nil,
               dispatched_at: nil,
               completed_at: nil
           }}
        else
          {id, sg}
        end
      end)

    updated = %{
      plan
      | sub_goals: reset_sgs,
        version: plan.version + 1,
        replan_count: plan.replan_count + 1,
        status: :active,
        updated_at: DateTime.utc_now()
    }

    {:ok, propagate_readiness(updated)}
  end

  @spec progress(t()) :: map()
  def progress(%__MODULE__{sub_goals: sgs} = plan) do
    by_status =
      sgs
      |> Map.values()
      |> Enum.group_by(& &1.status)

    total = map_size(sgs)
    completed = length(Map.get(by_status, :completed, []))

    %{
      plan_id: plan.id,
      initiative_id: plan.initiative_id,
      plan_status: plan.status,
      total: total,
      completed: completed,
      dispatched: length(Map.get(by_status, :dispatched, [])),
      ready: length(Map.get(by_status, :ready, [])),
      pending: length(Map.get(by_status, :pending, [])),
      failed: length(Map.get(by_status, :failed, [])),
      blocked: length(Map.get(by_status, :blocked, [])),
      stalled: length(Map.get(by_status, :stalled, [])),
      suspended: length(Map.get(by_status, :suspended, [])),
      percent_complete: if(total > 0, do: round(completed / total * 100), else: 0),
      version: plan.version,
      replan_count: plan.replan_count,
      discovery_count: plan.discovery_count
    }
  end

  @spec dependency_results(t(), SubGoal.t()) :: %{String.t() => map()}
  def dependency_results(%__MODULE__{sub_goals: sgs}, %SubGoal{depends_on: deps}) do
    Enum.reduce(deps, %{}, fn dep_id, acc ->
      case Map.get(sgs, dep_id) do
        %SubGoal{result: result} when not is_nil(result) -> Map.put(acc, dep_id, result)
        _ -> acc
      end
    end)
  end

  @spec sibling_context(t(), SubGoal.t()) :: [map()]
  def sibling_context(%__MODULE__{sub_goals: sgs}, %SubGoal{id: id}) do
    sgs
    |> Map.values()
    |> Enum.reject(&(&1.id == id))
    |> Enum.map(fn sg ->
      %{"id" => sg.id, "goal" => sg.goal, "status" => Atom.to_string(sg.status)}
    end)
  end

  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = plan) do
    %{
      id: plan.id,
      initiative_id: plan.initiative_id,
      status: Atom.to_string(plan.status),
      sub_goals: Map.new(plan.sub_goals, fn {id, sg} -> {id, SubGoal.to_map(sg)} end),
      execution_order: plan.execution_order,
      created_at: plan.created_at && DateTime.to_iso8601(plan.created_at),
      updated_at: plan.updated_at && DateTime.to_iso8601(plan.updated_at),
      version: plan.version,
      replan_count: plan.replan_count,
      discovery_count: plan.discovery_count,
      metadata: plan.metadata
    }
  end

  @spec from_map(map()) :: t()
  def from_map(m) when is_map(m) do
    sub_goals =
      (m["sub_goals"] || %{})
      |> Map.new(fn {id, sg} -> {id, SubGoal.from_map(Map.put_new(sg, "id", id))} end)

    %__MODULE__{
      id: m["id"],
      initiative_id: m["initiative_id"],
      status: safe_status(m["status"]),
      sub_goals: sub_goals,
      execution_order: m["execution_order"] || Map.keys(sub_goals),
      created_at: parse_dt(m["created_at"]),
      updated_at: parse_dt(m["updated_at"]),
      version: m["version"] || 1,
      replan_count: m["replan_count"] || 0,
      discovery_count: m["discovery_count"] || 0,
      metadata: m["metadata"] || %{}
    }
  end

  @statuses ~w(drafting active completed failed blocked abandoned)a

  defp safe_status(s) when s in @statuses, do: s

  defp safe_status(s) when is_binary(s) do
    case Enum.find(@statuses, &(Atom.to_string(&1) == s)) do
      nil ->
        Crane.FailSoft.record("plan.from_map", %RuntimeError{
          message: "unknown plan status #{inspect(s)} restored as :drafting"
        })

        :drafting

      st ->
        st
    end
  end

  defp safe_status(_), do: :drafting

  defp parse_dt(%DateTime{} = dt), do: dt

  defp parse_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp parse_dt(_), do: nil

  defp recompute_order(%__MODULE__{sub_goals: sgs} = plan) do
    sorted = topo_sort(sgs)
    %{plan | execution_order: sorted}
  end

  defp propagate_readiness(%__MODULE__{sub_goals: sgs} = plan) do
    updated_sgs =
      Map.new(sgs, fn {id, sg} ->
        if sg.status == :pending and all_deps_completed?(sgs, sg.depends_on) do
          {id, %{sg | status: :ready}}
        else
          {id, sg}
        end
      end)

    %{plan | sub_goals: updated_sgs}
  end

  defp all_deps_completed?(_sgs, []), do: true

  defp all_deps_completed?(sgs, deps) do
    Enum.all?(deps, fn dep_id ->
      case Map.get(sgs, dep_id) do
        %SubGoal{status: :completed} -> true
        _ -> false
      end
    end)
  end

  defp find_dependents(%__MODULE__{sub_goals: sgs}, target_id) do
    sgs
    |> Map.values()
    |> Enum.filter(fn sg -> target_id in sg.depends_on end)
    |> Enum.map(& &1.id)
  end

  defp maybe_complete_plan(%__MODULE__{sub_goals: sgs} = plan) do
    nodes = Map.values(sgs)
    all_completed? = Enum.all?(nodes, &(&1.status == :completed))
    any_live? = live_nodes(plan) != []
    any_failed? = Enum.any?(nodes, &(&1.status == :failed))

    cond do
      all_completed? -> %{plan | status: :completed}
      not any_live? and any_failed? -> %{plan | status: :failed}
      true -> plan
    end
  end

  defp live_nodes(%__MODULE__{sub_goals: sgs}) do
    sgs
    |> Map.values()
    |> Enum.filter(&(&1.status in @live_statuses and not doomed?(sgs, &1, [])))
  end

  defp doomed?(_sgs, %SubGoal{status: st}, _seen) when st in [:failed, :blocked], do: true

  defp doomed?(sgs, %SubGoal{id: id, depends_on: deps}, seen) do
    if id in seen do
      false
    else
      Enum.any?(deps, fn dep_id ->
        case Map.get(sgs, dep_id) do
          %SubGoal{} = dep -> doomed?(sgs, dep, [id | seen])
          nil -> false
        end
      end)
    end
  end

  defp has_any_failed?(%__MODULE__{sub_goals: sgs}) do
    sgs |> Map.values() |> Enum.any?(&(&1.status == :failed))
  end

  defp topo_sort(sub_goals) do
    ids = Map.keys(sub_goals)

    in_degree =
      Map.new(ids, fn id ->
        sg = Map.get(sub_goals, id)
        deps = if sg, do: sg.depends_on, else: []
        distinct_deps = deps |> Enum.filter(&Map.has_key?(sub_goals, &1)) |> Enum.uniq()
        {id, length(distinct_deps)}
      end)

    queue = ids |> Enum.filter(&(Map.get(in_degree, &1) == 0))
    do_topo_sort(queue, in_degree, sub_goals, [])
  end

  defp do_topo_sort([], _in_degree, _sub_goals, result), do: Enum.reverse(result)

  defp do_topo_sort([current | rest], in_degree, sub_goals, result) do
    dependents =
      sub_goals
      |> Map.values()
      |> Enum.filter(fn sg -> current in sg.depends_on end)
      |> Enum.map(& &1.id)

    updated_in_degree =
      Enum.reduce(dependents, in_degree, fn dep_id, acc ->
        Map.update(acc, dep_id, 0, &max(&1 - 1, 0))
      end)

    newly_ready = Enum.filter(dependents, &(Map.get(updated_in_degree, &1) == 0))
    new_queue = rest ++ newly_ready

    do_topo_sort(new_queue, updated_in_degree, sub_goals, [current | result])
  end
end
