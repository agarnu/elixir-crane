# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat.RefusalRule do
  @moduledoc """
  This module decides when a watch seat's refusal rule fires, based on a list of attempt
  records that each carry a timestamp `at` and a `routes` list, with an optional `type` field.
  The look-back window is measured back from the newest attempt and is fixed at 15 minutes.
  The rule fires if any attempt has type restriction_passed, or if the window holds at least a
  call-count threshold of attempts covering at least a route-count threshold of distinct
  routes. The thresholds come from application config and default to 3 each. When the rule
  fires, the summary map is returned; otherwise the result is nil.
  - span_s/0 returns the window length in seconds.
  - calls/0 and routes/0 read the thresholds from the application environment.
  - fire/3 takes the attempts and optional thresholds and returns the summary or nil.
  """

  @span_s 15 * 60
  @default_calls 3
  @default_routes 3

  def span_s, do: @span_s
  def calls, do: Application.get_env(:crane, :orchestrator_watch_refusal_calls, @default_calls)
  def routes, do: Application.get_env(:crane, :orchestrator_watch_refusal_routes, @default_routes)

  @spec fire([map()], pos_integer(), pos_integer()) :: map() | nil
  def fire(attempts, calls \\ calls(), routes \\ routes())

  def fire([], _calls, _routes), do: nil

  def fire(attempts, calls, routes) do
    sorted = Enum.sort_by(attempts, & &1.at)
    newest = List.last(sorted).at
    inside = Enum.filter(sorted, &(newest - &1.at <= @span_s))
    distinct = inside |> Enum.flat_map(& &1.routes) |> Enum.uniq()

    passed? = Enum.any?(inside, &(Map.get(&1, :type) == "restriction_passed"))

    if passed? or (length(inside) >= calls and length(distinct) >= routes) do
      %{
        calls: length(inside),
        routes: distinct,
        attempts: inside,
        bar: %{calls: calls, routes: routes},
        passed: passed?
      }
    end
  end
end
