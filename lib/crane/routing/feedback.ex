# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Routing.Feedback do
  @moduledoc """
  Builds and caches routing feedback scores for backend and model pairs. It reads metered API
  cost events from the cost stream and health counters from the health gate, then combines
  them into one entry per pair. A penalty is derived from realized cost relative to a blended
  baseline and from consecutive and total failure counts, and is clamped to a fixed range. The
  computed snapshot is kept in persistent term storage and recomputed after a configurable
  time-to-live. The window, time-to-live, and read limit can be set through application
  environment keys.
  - lookup/2 returns the entry for a backend and model pair.
  - penalty/1 converts an entry into a penalty score.
  - snapshot/0 returns the cached snapshot, refreshing it when stale.
  - refresh/0 forces a recomputation.
  - reset/0 clears the cached snapshot.
  """

  require Logger

  alias Crane.CostLedger
  alias Crane.EventLog
  alias Crane.Vendor.HealthGate

  @snapshot_key {__MODULE__, :snapshot}

  @cost_stream "cost:usage"

  @default_window_ms 7 * 24 * 60 * 60 * 1000
  @default_ttl_ms 15 * 60 * 1000
  @default_read_limit 20_000
  @min_cost_samples 5
  @max_penalty 25
  @max_cost_component 15
  @max_reliability_component 10
  @consecutive_weight 4
  @broken_total_cap 4

  @type key :: {String.t(), String.t()}
  @type entry :: %{
          samples: non_neg_integer(),
          mean_micro_usd_per_call: non_neg_integer() | nil,
          consecutive_broken: non_neg_integer(),
          broken_total: non_neg_integer()
        }

  @spec lookup(atom() | String.t(), String.t()) :: entry() | nil
  def lookup(backend, model) when is_binary(model) do
    snapshot().entries[{to_string(backend), model}]
  end

  @spec penalty(entry() | nil) :: non_neg_integer()
  def penalty(nil), do: 0

  def penalty(%{} = entry) do
    clamp(
      cost_component(entry) + reliability_component(entry),
      -@max_cost_component,
      @max_penalty
    )
  end

  @spec max_penalty() :: non_neg_integer()
  def max_penalty, do: @max_penalty

  @spec max_bonus() :: non_neg_integer()
  def max_bonus, do: @max_cost_component

  @spec snapshot() :: %{
          entries: %{key() => entry()},
          computed_at_ms: integer(),
          window_cut: boolean()
        }
  def snapshot do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@snapshot_key, nil) do
      %{computed_at_ms: at} = snap -> if now - at < ttl_ms(), do: snap, else: refresh()
      nil -> refresh()
    end
  end

  @spec refresh() :: %{
          entries: %{key() => entry()},
          computed_at_ms: integer(),
          window_cut: boolean()
        }
  def refresh do
    {entries, window_cut} = build_entries()

    snapshot = %{
      entries: entries,
      computed_at_ms: System.monotonic_time(:millisecond),
      window_cut: window_cut
    }

    :persistent_term.put(@snapshot_key, snapshot)
    snapshot
  end

  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@snapshot_key)
    :ok
  end

  @doc false
  def cost_component(%{samples: n}) when n < @min_cost_samples, do: 0

  def cost_component(%{mean_micro_usd_per_call: nil}), do: 0

  def cost_component(%{mean_micro_usd_per_call: mean}) do
    case CostLedger.call_cost_profile().blended_call_micro_usd do
      baseline when is_integer(baseline) and baseline > 0 ->
        mean
        |> Kernel./(baseline)
        |> Kernel.-(1)
        |> Kernel.*(@max_cost_component)
        |> round()
        |> clamp(-@max_cost_component, @max_cost_component)

      _ ->
        0
    end
  end

  def cost_component(_), do: 0
  @doc false
  def reliability_component(%{consecutive_broken: c, broken_total: t})
      when is_integer(c) and is_integer(t) do
    min(@max_reliability_component, c * @consecutive_weight + min(@broken_total_cap, t))
  end

  def reliability_component(_), do: 0

  defp build_entries do
    {cost, window_cut} = cost_index()
    health = health_index()

    Enum.reduce(Map.keys(health), cost, fn key, acc ->
      Map.put_new(acc, key, %{samples: 0, mean_micro_usd_per_call: nil})
    end)
    |> Map.new(fn {key, agg} ->
      h = Map.get(health, key, %{consecutive_broken: 0, broken_total: 0})

      {key,
       %{
         samples: agg.samples,
         mean_micro_usd_per_call: agg.mean_micro_usd_per_call,
         consecutive_broken: h.consecutive_broken,
         broken_total: h.broken_total
       }}
    end)
    |> then(&{&1, window_cut})
  end

  defp cost_index do
    cutoff = System.system_time(:millisecond) - window_ms()
    events = read_cost_events()
    window_cut = window_cut?(events, cutoff)

    if window_cut do
      Logger.warning(
        "[routing_feedback] the cost stream read (#{read_limit()} events) does not reach back " <>
          "the whole #{div(window_ms(), 3_600_000)} h window — the realized-cost means cover less; " <>
          "raise :routing_feedback_read_limit"
      )
    end

    events
    |> Enum.filter(&(Map.get(&1, :type) == "metered"))
    |> Enum.reduce(%{}, fn event, acc ->
      payload = Map.get(event, :payload) || %{}

      with {:ok, at_ms} when at_ms >= cutoff <- event_at_ms(event),
           {:ok, micro_usd} <- amount(payload),
           "api" <- Map.get(payload, "category"),
           {:ok, key} <- cost_key(payload) do
        Map.update(acc, key, {1, micro_usd}, fn {n, sum} -> {n + 1, sum + micro_usd} end)
      else
        _ -> acc
      end
    end)
    |> Map.new(fn {key, {n, sum}} ->
      {key, %{samples: n, mean_micro_usd_per_call: div(sum, n)}}
    end)
    |> then(&{&1, window_cut})
  end

  @doc false
  def window_cut?(events, cutoff) do
    length(events) >= read_limit() and
      Enum.all?(events, fn e -> match?({:ok, at} when at >= cutoff, event_at_ms(e)) end)
  end

  defp read_cost_events do
    source().(@cost_stream, read_limit())
  rescue
    e ->
      Logger.warning("[routing_feedback] cost stream read failed: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Logger.warning("[routing_feedback] cost stream read exited: #{inspect(reason)}")
      []
  end

  defp cost_key(payload) do
    backend = Map.get(payload, "profile") || Map.get(payload, "backend") || "unattributed"
    model = Map.get(payload, "model")

    if is_binary(model) and model != "" do
      {:ok, {to_string(backend), model}}
    else
      :error
    end
  end

  defp amount(%{"micro_usd" => n}) when is_integer(n), do: {:ok, n}
  defp amount(%{"micro_usd" => n}) when is_float(n), do: {:ok, round(n)}
  defp amount(_), do: :error

  defp event_at_ms(%{at: %DateTime{} = at}), do: {:ok, DateTime.to_unix(at, :millisecond)}

  defp event_at_ms(%{at: %NaiveDateTime{} = at}),
    do: {:ok, at |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix(:millisecond)}

  defp event_at_ms(_), do: :error

  defp health_index do
    HealthGate.status()
    |> Map.new(fn {{profile_id, model}, e} ->
      {{to_string(profile_id), model},
       %{
         consecutive_broken: Map.get(e, :consecutive_broken, 0),
         broken_total: Map.get(e, :broken_total, 0)
       }}
    end)
  catch
    :exit, reason ->
      Crane.FailSoft.record("feedback.health_index", {:exit, reason})
      %{}
  end

  defp source,
    do: Application.get_env(:crane, :routing_feedback_source_fn, &EventLog.recent/2)

  defp window_ms, do: Application.get_env(:crane, :routing_feedback_window_ms, @default_window_ms)
  defp ttl_ms, do: Application.get_env(:crane, :routing_feedback_ttl_ms, @default_ttl_ms)

  defp read_limit,
    do: Application.get_env(:crane, :routing_feedback_read_limit, @default_read_limit)

  defp clamp(n, lo, hi), do: n |> max(lo) |> min(hi)
end
