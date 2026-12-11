# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.Ledger do
  @moduledoc """
  Reports where a sub-goal stands in the orchestrator's engine event stream: not started,
  dispatched, or completed. It reads the most recent 500 events, keeps those matching a given
  initiative and sub-goal pair, and classifies the newest one, returning its job id when
  present. Reader failures are recorded through the fail-soft channel and reported as not
  started. It also decides whether a sub-goal should be consulted, which is false once the
  sub-goal has a positive retry count.
  - status/2 and status/3 return the status of a sub-goal
  - lookup/2 and lookup/3 return the status together with the job id
  - consult?/1 reports whether a sub-goal should be consulted
  """

  alias Crane.EventLog

  @stream "orchestrator:engine"
  @history_limit 500

  @type status :: :completed | :dispatched | :not_started

  @spec status(String.t(), String.t(), (String.t(), pos_integer() -> [map()])) :: status()
  def status(initiative_id, sub_goal_id, reader \\ &EventLog.recent/2) do
    {status, _job_id} = lookup(initiative_id, sub_goal_id, reader)
    status
  end

  @spec lookup(String.t(), String.t(), (String.t(), pos_integer() -> [map()])) ::
          {status(), String.t() | nil}
  def lookup(initiative_id, sub_goal_id, reader \\ &EventLog.recent/2) do
    rows =
      reader.(@stream, @history_limit)
      |> Enum.filter(&matches?(&1, initiative_id, sub_goal_id))
      |> Enum.sort_by(& &1.at, {:desc, DateTime})

    case classify_with_job(List.first(rows)) do
      {status, nil} when status in [:completed, :dispatched] ->
        {status, Enum.find_value(rows, &job_id_of/1)}

      other ->
        other
    end
  rescue
    e ->
      Crane.FailSoft.record("ledger.status", e)
      {:not_started, nil}
  catch
    :exit, reason ->
      Crane.FailSoft.record("ledger.status", %RuntimeError{
        message: "reader exited: #{inspect(reason)}"
      })

      {:not_started, nil}
  end

  @spec consult?(Crane.Orchestrator.SubGoal.t()) :: boolean()
  def consult?(%Crane.Orchestrator.SubGoal{retry_count: n}) when is_integer(n) and n > 0,
    do: false

  def consult?(_sg), do: true

  defp matches?(%{payload: payload}, initiative_id, sub_goal_id) do
    Map.get(payload, "initiative_id") == initiative_id and
      Map.get(payload, "sub_goal_id") == sub_goal_id
  end

  defp matches?(_event, _initiative_id, _sub_goal_id), do: false

  defp classify_with_job(nil), do: {:not_started, nil}
  defp classify_with_job(%{type: "sub_goal_completed"} = e), do: {:completed, job_id_of(e)}
  defp classify_with_job(%{type: "sub_goal_dispatched"} = e), do: {:dispatched, job_id_of(e)}
  defp classify_with_job(%{type: "sub_goal_retrying"}), do: {:dispatched, nil}
  defp classify_with_job(%{type: "sub_goal_stalled"}), do: {:dispatched, nil}
  defp classify_with_job(%{type: "sub_goal_suspended"}), do: {:dispatched, nil}
  defp classify_with_job(%{type: "sub_goal_resumed"}), do: {:not_started, nil}
  defp classify_with_job(_other), do: {:not_started, nil}

  defp job_id_of(%{payload: payload}) when is_map(payload) do
    case Map.get(payload, "job_id") || Map.get(payload, :job_id) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp job_id_of(_), do: nil
end
