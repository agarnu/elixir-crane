# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.Ending do
  @moduledoc """
  Classifies how a job ended when it produced no answer. It recognizes infrastructure halts,
  such as the language model being unavailable, a timeout, or a failed process spawn, using
  either recorded job events or the job's turn trajectory. It also describes unanswered
  outcomes as short text and reports whether the model halted before it ever spoke.
  - unanswered/1 returns a description for a halted or errored job, or nil when there is
    nothing to report.
  - halt_of/2 looks up the halt for a job id, checking the recent event stream first and then
    the turns. Failures are recorded and yield nil.
  - never_ran?/1 reports whether the halt happened before the model produced any output.
  - describe/1 formats a halt as text, including its step.
  """

  alias Crane.TrajectoryExtractor

  @type halt :: %{halt: atom(), step: integer() | nil, ran: boolean()}

  @halts %{
    "llm_unavailable" => :llm_unavailable,
    "llm_timeout" => :llm_timeout,
    "process_spawn_failed" => :process_spawn_failed
  }

  @spec unanswered(term()) :: String.t() | nil
  def unanswered({:done, %{} = r}) do
    if get(r, :halted) == true and not is_binary(get(r, :result)),
      do: "halted: #{inspect(get(r, :reason)) |> String.slice(0, 80)}"
  end

  def unanswered({:error, :budget_exceeded}), do: nil

  def unanswered({:error, reason}),
    do: "ended in error: #{inspect(reason) |> String.slice(0, 80)}"

  def unanswered(_), do: nil

  @spec halt(term()) :: halt() | nil
  def halt({:done, %{} = r}), do: halt(r)

  def halt(%{} = r) do
    if get(r, :halted) == true and not is_binary(get(r, :result)) do
      case get(r, :reason) do
        reason when reason in [:llm_unavailable, "llm_unavailable"] ->
          build(:llm_unavailable, get(r, :steps))

        _ ->
          nil
      end
    end
  end

  def halt(_), do: nil

  @spec halt_of(String.t(), keyword()) :: halt() | nil
  def halt_of(job_id, opts \\ [])

  def halt_of(job_id, opts) when is_binary(job_id) do
    recorded(job_id, opts) || from_turns(job_id, opts)
  rescue
    e ->
      Crane.FailSoft.record("jobs_ending.halt_of", e)
      nil
  catch
    :exit, reason ->
      Crane.FailSoft.record("jobs_ending.halt_of", {:exit, reason})
      nil
  end

  def halt_of(_, _), do: nil

  @spec never_ran?(halt() | nil) :: boolean()
  def never_ran?(%{ran: false}), do: true
  def never_ran?(_), do: false

  @spec describe(halt()) :: String.t()
  def describe(%{halt: halt, step: step, ran: ran}) do
    "#{halt} at step #{step || "?"}" <> if(ran, do: "", else: " (the model never spoke)")
  end

  defp recorded(job_id, opts) do
    events_fn = Keyword.get(opts, :events_fn, fn stream -> Crane.EventLog.recent(stream, 50) end)

    Enum.find_value(events_fn.("job:#{job_id}"), fn
      %{type: "infrastructure_halt", payload: p} when is_map(p) ->
        build(Map.get(@halts, to_string(get(p, :halt)), :infrastructure), get(p, :step))

      _ ->
        nil
    end)
  end

  defp from_turns(job_id, opts) do
    turns = Keyword.get(opts, :turns_fn, &Crane.ContextBuffer.get/1).(job_id) || []

    case TrajectoryExtractor.infrastructure_halt(turns) do
      nil -> nil
      halt -> build(halt, TrajectoryExtractor.halt_evidence(turns, halt)[:step])
    end
  end

  defp build(:process_spawn_failed, step),
    do: %{halt: :process_spawn_failed, step: int(step), ran: true}

  defp build(halt, step), do: %{halt: halt, step: int(step), ran: int(step) != 1}

  defp int(n) when is_integer(n), do: n

  defp int(n) when is_binary(n) do
    case Integer.parse(n) do
      {i, ""} -> i
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp get(m, k), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
end
