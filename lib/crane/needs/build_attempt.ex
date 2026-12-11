# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Needs.BuildAttempt do
  @moduledoc """
  Coordinates build attempts for a named kind of build, where each attempt is a job that a
  caller can wait on. It decides whether a build should run for a name (already present, not
  offered, or the builder's mode for the seam), launches a job or joins one already in flight,
  and polls until that job finishes or a hold timeout elapses. It then asks the builder's
  callbacks to derive an outcome, adds seam, requester, and timing data, and appends started,
  completed, or failed events to the builder's stream. In-flight jobs are tracked per kind and
  name in a named ETS table.
  - builder_for/1 and builders/0 resolve a builder for a kind from application config.
  - decide/4 returns :present, :not_offered, or the builder's mode.
  - run/3 starts or joins a build, holds until it ends, and returns the outcome.
  - launch_or_join/3 starts or joins a build without holding.
  - in_flight/2 returns the tracked job id for a kind and name, or nil.
  """

  require Logger

  @callback kind() :: String.t()
  @callback stream() :: String.t()
  @callback offered?(String.t()) :: boolean()
  @callback present?(String.t()) :: boolean()
  @callback mode(atom()) :: :off | :observe | :enact
  @callback launch(String.t(), keyword()) :: {:ok, String.t(), map()} | {:error, term()}
  @callback research(String.t()) :: map()
  @callback outcome([map()], String.t(), boolean()) :: map()
  @callback usable?(String.t()) :: boolean()
  @optional_callbacks usable?: 1

  @table :crane_build_attempts
  @hold_poll_ms 2_000
  @builders %{}

  def builder_for(kind) when is_binary(kind), do: Map.get(builders(), kind)
  def builder_for(_), do: nil

  def builders, do: Application.get_env(:crane, :build_attempt_builders, @builders)

  def decide(builder, name, seam, opts \\ []) do
    present_fn = Keyword.get(opts, :present_fn, &builder.present?/1)
    offered_fn = Keyword.get(opts, :offered_fn, &builder.offered?/1)

    cond do
      present_fn.(name) -> :present
      not offered_fn.(name) -> :not_offered
      true -> builder.mode(seam)
    end
  end

  def run(builder, name, opts) when is_binary(name) do
    ensure_table()
    kind = builder.kind()
    log = Keyword.get(opts, :log, Crane.EventLog)
    seam = Keyword.get(opts, :seam, "unknown")
    requester = Keyword.get(opts, :requester)
    now_fn = Keyword.get(opts, :now_fn, fn -> System.monotonic_time(:millisecond) end)
    started_ms = now_fn.()

    with {:ok, job_id, joined?, research} <- start_or_join(builder, name, requester, opts) do
      log.append(builder.stream(), "#{kind}_build_started", %{
        "seam" => seam,
        "requester" => requester,
        kind => name,
        "job_id" => job_id,
        "joined" => joined?,
        "siblings" => Enum.map(research[:siblings] || [], & &1.name),
        "omitted" => research[:omitted] || []
      })

      Logger.info(
        "[build-attempt] #{kind} #{name}: holding #{requester || "a direct call"} on #{job_id}#{if joined?, do: " (joined)", else: ""}"
      )

      wait = hold(job_id, Keyword.fetch!(opts, :hold_ms), opts)
      if wait == :ended, do: note_ended(kind, name, job_id)

      present? = Keyword.get(opts, :present_fn, &builder.present?/1).(name)
      usable? = present? == true and usable(builder, name, opts)
      events = Keyword.get(opts, :job_events_fn, &job_events/1).(job_id)

      outcome =
        events
        |> builder.outcome(name, present?)
        |> Map.put("authored", present? == true)
        |> Map.put("usable", usable?)
        |> Map.merge(%{
          "seam" => seam,
          "requester" => requester,
          "job_id" => job_id,
          "joined" => joined?,
          "wait" => Atom.to_string(wait),
          "waited_ms" => now_fn.() - started_ms
        })

      log.append(builder.stream(), "#{kind}_build_completed", outcome)
      {:ok, if(usable?, do: :built, else: :not_built), outcome}
    else
      {:error, reason} ->
        log.append(builder.stream(), "#{kind}_build_failed", %{
          "seam" => seam,
          "requester" => requester,
          kind => name,
          "reason" => reason |> inspect() |> String.slice(0, 300)
        })

        {:error, reason}
    end
  end

  defp usable(builder, name, opts) do
    cond do
      fun = Keyword.get(opts, :usable_fn) -> fun.(name) == true
      function_exported?(builder, :usable?, 1) -> builder.usable?(name) == true
      true -> true
    end
  end

  def in_flight(kind, name) do
    ensure_table()

    case :ets.lookup(@table, {kind, name}) do
      [{_, job_id, _since}] -> job_id
      _ -> nil
    end
  end

  def init_table, do: ensure_table()

  @doc false
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      try do
        :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  @doc false
  def reset(kind) do
    ensure_table()
    :ets.match_delete(@table, {{kind, :_}, :_, :_})
    :ok
  end

  def launch_or_join(builder, name, opts) when is_binary(name) do
    ensure_table()
    start_or_join(builder, name, Keyword.get(opts, :requester), opts)
  end

  defp start_or_join(builder, name, requester, opts) do
    kind = builder.kind()
    done_fn = Keyword.get(opts, :done_fn, &job_done?/1)

    live =
      case in_flight(kind, name) do
        nil ->
          nil

        job_id ->
          if done_fn.(job_id) do
            note_ended(kind, name, job_id)
            nil
          else
            job_id
          end
      end

    case live do
      nil ->
        case builder.launch(name, Keyword.put(opts, :requester, requester)) do
          {:ok, job_id, research} ->
            :ets.insert(@table, {{kind, name}, job_id, System.system_time(:millisecond)})
            {:ok, job_id, false, research}

          {:error, _} = err ->
            err
        end

      job_id ->
        {:ok, job_id, true, builder.research(name)}
    end
  end

  defp note_ended(kind, name, job_id) do
    case :ets.lookup(@table, {kind, name}) do
      [{_, ^job_id, _}] -> :ets.delete(@table, {kind, name})
      _ -> :ok
    end
  end

  @doc false
  def hold(job_id, remaining_ms, opts) do
    done_fn = Keyword.get(opts, :done_fn, &job_done?/1)
    poll_ms = Keyword.get(opts, :poll_ms, @hold_poll_ms)

    cond do
      done_fn.(job_id) ->
        :ended

      remaining_ms <= 0 ->
        :timeout

      true ->
        Process.sleep(min(poll_ms, max(remaining_ms, 1)))
        hold(job_id, remaining_ms - poll_ms, opts)
    end
  end

  @doc false
  def job_done?(job_id) do
    budget_gone? =
      case Crane.StepBudget.status(job_id) do
        {:error, :not_registered} -> true
        _ -> false
      end

    worker_gone? =
      case Registry.lookup(Crane.JobRegistry, job_id) do
        [{pid, _} | _] -> not Process.alive?(pid)
        _ -> true
      end

    budget_gone? and worker_gone?
  rescue
    e ->
      Crane.FailSoft.record("build_attempt.job_done?", e)
      false
  catch
    :exit, reason ->
      Crane.FailSoft.record("build_attempt.job_done?", {:exit, reason})
      false
  end

  @doc false
  def job_events(job_id) do
    Crane.EventLog.recent("job:" <> job_id, 200)
  rescue
    e ->
      Crane.FailSoft.record("build_attempt.job_events", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("build_attempt.job_events", {:exit, reason})
      []
  end
end
