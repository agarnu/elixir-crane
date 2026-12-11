# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat.RateRule do
  @moduledoc """
  Decides which event types in a watch seat's current counts are running hot compared with
  their baselines. A type is flagged only when its count exceeds both a configured floor and
  the busiest 15-minute value recorded for that type. When no baselines are supplied, the rule
  returns :blind instead of flagging anything. Flagged types are sorted by how far they exceed
  their baseline, then by type name.
  - floor/0 reads :orchestrator_watch_rate_floor from application config, defaulting to 5.
  - fire/3 returns :blind for nil baselines, otherwise a list of maps with type, count, and
    weekly_busiest_15m.
  - A baseline may be a map with a busiest key or a plain integer. Types with no usable
    baseline are treated as 0.
  """

  @default_floor 5

  def floor, do: Application.get_env(:crane, :orchestrator_watch_rate_floor, @default_floor)

  @spec fire(map(), map() | nil, non_neg_integer()) ::
          :blind
          | [%{type: String.t(), count: pos_integer(), weekly_busiest_15m: non_neg_integer()}]
  def fire(_counts, nil, _floor), do: :blind

  def fire(counts, baselines, floor) when is_map(counts) and is_map(baselines) do
    counts
    |> Enum.flat_map(fn {type, n} ->
      base = busiest(baselines, type)
      if n > floor and n > base, do: [%{type: type, count: n, weekly_busiest_15m: base}], else: []
    end)
    |> Enum.sort_by(&{-(&1.count - &1.weekly_busiest_15m), &1.type})
  end

  defp busiest(baselines, type) do
    case Map.get(baselines, type) do
      %{busiest: b} when is_integer(b) -> b
      b when is_integer(b) -> b
      _ -> 0
    end
  end
end
