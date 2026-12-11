# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace.Allowance do
  @moduledoc """
  Per-day budget ledger for evolution work, kept in a public ETS table. It counts activations
  and workshops against daily limits and gives activations in the closer band a separate share
  of the activation limit. The activation limit rises with traces marked as earned that day,
  within configured floor and cap values. Errors are recorded through the fail-soft path and
  treated as an exhausted allowance rather than raised.
  - take/3 reserves one unit of :activation or :workshop, returning {:error,
    :allowance_exhausted} or {:error, :closer_share} when a limit is reached.
  - give_back/3 releases a unit taken earlier.
  - earn/2 marks a trace as earned for its day, which raises that day's activation limit.
  - skip_noted?/2 records a trace skip once per day.
  - status/1 reports usage, limits, earned count, and the evolution mode.
  """

  @table :crane_trace_allowance
  @kinds [:activation, :workshop]

  def ensure_table do
    if :ets.whereis(@table) == :undefined, do: :ets.new(@table, [:named_table, :public, :set])
    :ok
  rescue
    ArgumentError -> :ok
  end

  def reset do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  def checked?, do: Crane.Evolution.mode() != :off

  def enforced?, do: Crane.Evolution.mode() == :enact

  @spec take(:activation | :workshop, DateTime.t(), keyword()) ::
          :ok | {:error, :allowance_exhausted | :closer_share}
  def take(kind, now \\ DateTime.utc_now(), opts \\ []) when kind in @kinds do
    ensure_table()
    day = day(now)
    closer? = kind == :activation and Keyword.get(opts, :band) == :closer

    cond do
      used(kind, day) >= limit(kind, day) ->
        {:error, :allowance_exhausted}

      closer? and used(:activation_closer, day) >= closer_limit(day) ->
        {:error, :closer_share}

      true ->
        :ets.update_counter(@table, {day, kind}, 1, {{day, kind}, 0})

        if closer?,
          do:
            :ets.update_counter(
              @table,
              {day, :activation_closer},
              1,
              {{day, :activation_closer}, 0}
            )

        :ok
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_allowance.take", e)
      {:error, :allowance_exhausted}
  catch
    kind_, reason ->
      Crane.FailSoft.record("trace_allowance.take", {kind_, reason})
      {:error, :allowance_exhausted}
  end

  def give_back(kind, now \\ DateTime.utc_now(), opts \\ []) when kind in @kinds do
    ensure_table()
    day = day(now)
    if used(kind, day) > 0, do: :ets.update_counter(@table, {day, kind}, -1)

    if kind == :activation and Keyword.get(opts, :band) == :closer and
         used(:activation_closer, day) > 0,
       do: :ets.update_counter(@table, {day, :activation_closer}, -1)

    :ok
  end

  def closer_limit(day) do
    share = Map.get(Crane.Evolution.params(), :closer_share, 0.5)
    max(2, floor(limit(:activation, day) * share))
  end

  def band(s) when is_number(s),
    do: if(s >= Crane.Trace.theta_seed(:closer), do: :closer, else: :below)

  def band(_), do: :below

  def note(kind, at, opts \\ []) when kind in @kinds do
    ensure_table()
    day = day(at)
    :ets.update_counter(@table, {day, kind}, 1, {{day, kind}, 0})

    if kind == :activation and Keyword.get(opts, :band) == :closer,
      do:
        :ets.update_counter(@table, {day, :activation_closer}, 1, {{day, :activation_closer}, 0})

    :ok
  rescue
    _ -> :ok
  end

  def earn(trace_id, at \\ DateTime.utc_now()) when is_binary(trace_id) do
    ensure_table()
    :ets.insert(@table, {{day(at), :earned, trace_id}, true})
    :ok
  rescue
    _ -> :ok
  end

  def earned(day) do
    ensure_table()
    :ets.select_count(@table, [{{{day, :earned, :_}, :_}, [], [true]}])
  end

  def used(kind, day) do
    ensure_table()

    case :ets.lookup(@table, {day, kind}) do
      [{_, n}] -> n
      _ -> 0
    end
  end

  def limit(:activation, day) do
    p = Crane.Evolution.params()
    raw = p.allowance_per_day + p.allowance_earn * earned(day)
    max(p.allowance_floor, min(p.allowance_cap, raw))
  end

  def limit(:workshop, _day), do: Crane.Evolution.params().workshops_per_day

  def skip_noted?(trace_id, now \\ DateTime.utc_now()) do
    ensure_table()
    not :ets.insert_new(@table, {{day(now), :skip, trace_id}, true})
  rescue
    _ -> false
  end

  def status(now \\ DateTime.utc_now()) do
    day = day(now)

    %{
      day: day,
      activations: %{
        used: used(:activation, day),
        limit: limit(:activation, day),
        closer_band: %{used: used(:activation_closer, day), limit: closer_limit(day)}
      },
      workshops: %{used: used(:workshop, day), limit: limit(:workshop, day)},
      earned: earned(day),
      mode: to_string(Crane.Evolution.mode())
    }
  rescue
    e ->
      Crane.FailSoft.record("trace_allowance.status", e)
      %{error: Exception.message(e)}
  end

  @doc false
  def day(%DateTime{} = at), do: at |> DateTime.to_date() |> Date.to_iso8601()

  def day(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> day(dt)
      _ -> day(DateTime.utc_now())
    end
  end

  def day(_), do: day(DateTime.utc_now())
end
