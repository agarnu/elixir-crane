# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.SubGoal do
  @moduledoc """
  Represents one sub-goal of an orchestrator plan: a unit of work with an id, goal text,
  status, dependencies, optional capability and actor assignment, priority, and a retry
  budget. It defines the allowed status and origin values, the defaults for new sub-goals, the
  retry check, and the reset applied before a retry. It converts sub-goals to and from plain
  maps, substituting safe values for missing or unknown fields and reporting unknown statuses
  through the fail-soft recorder. It also exposes the tool constraints that are set as a
  payload containing only deny_tools and max_tool_calls.
  - new/3 builds a pending sub-goal from keyword options.
  - retryable?/1 and prepare_retry/1 manage the retry count.
  - to_map/1 and from_map/1 handle serialization.
  """
  @type status ::
          :pending
          | :ready
          | :dispatched
          | :completed
          | :failed
          | :blocked
          | :stalled
          | :suspended

  @statuses ~w(pending ready dispatched completed failed blocked stalled suspended)a
  @origins ~w(planned discovered seeded remainder)a

  @type origin :: :planned | :discovered | :seeded | :remainder

  @type t :: %__MODULE__{
          id: String.t(),
          goal: String.t(),
          status: status(),
          depends_on: [String.t()],
          capability: String.t() | nil,
          actor_id: String.t() | nil,
          priority: non_neg_integer(),
          max_retries: non_neg_integer(),
          retry_count: non_neg_integer(),
          job_id: String.t() | nil,
          dispatched_at: DateTime.t() | nil,
          completed_at: DateTime.t() | nil,
          result: map() | nil,
          metadata: map(),
          constraints: map(),
          origin: origin()
        }

  defstruct [
    :id,
    :goal,
    status: :pending,
    depends_on: [],
    capability: nil,
    actor_id: nil,
    priority: 5,
    max_retries: 1,
    retry_count: 0,
    job_id: nil,
    dispatched_at: nil,
    completed_at: nil,
    result: nil,
    metadata: %{},
    constraints: %{},
    origin: :planned
  ]

  @spec new(String.t(), String.t(), keyword()) :: t()
  def new(id, goal, opts \\ []) do
    %__MODULE__{
      id: id,
      goal: goal,
      depends_on: Keyword.get(opts, :depends_on, []),
      capability: Keyword.get(opts, :capability),
      actor_id: Keyword.get(opts, :actor_id),
      priority: Keyword.get(opts, :priority, 5),
      max_retries: Keyword.get(opts, :max_retries, 1),
      metadata: Keyword.get(opts, :metadata, %{}),
      constraints: Keyword.get(opts, :constraints, %{}),
      origin: Keyword.get(opts, :origin, :planned)
    }
  end

  @spec constraints_payload(t()) :: map()
  def constraints_payload(%__MODULE__{constraints: constraints}) do
    %{}
    |> maybe_put_constraint("deny_tools", Map.get(constraints, :deny_tools))
    |> maybe_put_constraint("max_tool_calls", Map.get(constraints, :max_tool_calls))
  end

  defp maybe_put_constraint(map, _key, nil), do: map
  defp maybe_put_constraint(map, key, value), do: Map.put(map, key, value)

  @spec retryable?(t()) :: boolean()
  def retryable?(%__MODULE__{retry_count: count, max_retries: max}), do: count < max

  @spec prepare_retry(t()) :: t()
  def prepare_retry(%__MODULE__{} = sg) do
    %{
      sg
      | status: :ready,
        retry_count: sg.retry_count + 1,
        job_id: nil,
        dispatched_at: nil,
        completed_at: nil,
        result: nil
    }
  end

  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = sg) do
    %{
      id: sg.id,
      goal: sg.goal,
      status: Atom.to_string(sg.status),
      depends_on: sg.depends_on,
      capability: sg.capability,
      actor_id: sg.actor_id,
      priority: sg.priority,
      max_retries: sg.max_retries,
      retry_count: sg.retry_count,
      job_id: sg.job_id,
      dispatched_at: sg.dispatched_at && DateTime.to_iso8601(sg.dispatched_at),
      completed_at: sg.completed_at && DateTime.to_iso8601(sg.completed_at),
      result: sg.result,
      metadata: sg.metadata,
      constraints: sg.constraints,
      origin: Atom.to_string(sg.origin)
    }
  end

  @spec from_map(map()) :: t()
  def from_map(m) when is_map(m) do
    %__MODULE__{
      id: m["id"],
      goal: m["goal"] || "",
      status: safe_status(m["status"]),
      depends_on: m["depends_on"] || [],
      capability: m["capability"],
      actor_id: m["actor_id"],
      priority: m["priority"] || 5,
      max_retries: m["max_retries"] || 1,
      retry_count: m["retry_count"] || 0,
      job_id: m["job_id"],
      dispatched_at: parse_dt(m["dispatched_at"]),
      completed_at: parse_dt(m["completed_at"]),
      result: m["result"],
      metadata: m["metadata"] || %{},
      constraints: m["constraints"] || %{},
      origin: safe_origin(m["origin"])
    }
  end

  defp safe_status(v) when v in @statuses, do: v
  defp safe_status(nil), do: :pending

  defp safe_status(v) when is_binary(v) do
    case Enum.find(@statuses, &(Atom.to_string(&1) == v)) do
      nil ->
        Crane.FailSoft.record("sub_goal.from_map", %RuntimeError{
          message: "unknown sub-goal status #{inspect(v)} restored as :blocked"
        })

        :blocked

      s ->
        s
    end
  end

  defp safe_status(_), do: :blocked

  defp safe_origin(v) when v in @origins, do: v
  defp safe_origin(nil), do: :planned

  defp safe_origin(v) when is_binary(v),
    do: Enum.find(@origins, :planned, &(Atom.to_string(&1) == v))

  defp safe_origin(_), do: :planned

  defp parse_dt(nil), do: nil
  defp parse_dt(%DateTime{} = dt), do: dt

  defp parse_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end
end
