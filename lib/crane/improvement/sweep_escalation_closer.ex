# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.SweepEscalationCloser do
  @moduledoc """
  Closes out open escalation items on the address board that were raised from sweep findings
  about unused tools. Each item is matched to an actor and tool pair and judged against the
  current sweep and recent sweep history. It stays open while the gap is still flagged,
  resolves when the pair was used or the grant changed, and is dropped when the actor has no
  tool use in the window. Otherwise it closes provisionally and reopens if the pair is flagged
  again before the final close. Board writes happen only in enact mode; other modes return
  decisions unapplied, and off does nothing.
  - review/4 decides each open and provisional item against an observation
  - run/2 reviews, applies decisions in enact mode, and logs a summary
  - Config: :sweep_escalation_closer_mode, :sweep_escalation_grace_sweep_days,
    :sweep_escalation_fast_grace_sweep_days
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog

  @stream "improvement:board_closer"
  @source_prefix "sweep-escalation:"
  @default_grace 14
  @default_fast_grace 4
  @decider "system_sweep:sweep-escalation-closer"

  @type pair :: {String.t(), String.t()}
  @type observation :: %{
          required(:at) => DateTime.t(),
          required(:sweep_id) => String.t(),
          required(:flagged) => MapSet.t(),
          required(:window_actors) => MapSet.t(),
          required(:used) => %{pair() => non_neg_integer()},
          required(:visible) => %{String.t() => [String.t()]},
          required(:registered) => MapSet.t()
        }

  def mode, do: Application.get_env(:crane, :sweep_escalation_closer_mode, :enact)

  def grace, do: Application.get_env(:crane, :sweep_escalation_grace_sweep_days, @default_grace)

  def fast_grace,
    do: Application.get_env(:crane, :sweep_escalation_fast_grace_sweep_days, @default_fast_grace)

  @spec observation(DateTime.t(), String.t(), [map()], [map()], [map()]) :: observation()
  def observation(at, sweep_id, visibility, usage_events, unused_tools) do
    used =
      usage_events
      |> Enum.map(&{get(&1, "actor_id"), get(&1, "tool_name")})
      |> Enum.reject(fn {a, t} -> is_nil(a) or is_nil(t) end)
      |> Enum.frequencies()

    %{
      at: at,
      sweep_id: sweep_id,
      flagged: MapSet.new(unused_tools, &{get_any(&1, :actor_id), get_any(&1, :tool_name)}),
      window_actors: used |> Map.keys() |> MapSet.new(fn {a, _} -> a end),
      used: used,
      visible: Map.new(visibility, &{&1.actor_id, &1.tools}),
      registered: MapSet.new(visibility, & &1.actor_id)
    }
  end

  @spec history([map()]) :: [map()]
  def history(events) do
    events
    |> Enum.filter(&(Map.get(&1, :type) == "sweep_completed"))
    |> Enum.map(fn e ->
      at = to_dt(Map.get(e, :at))

      %{
        at: at,
        day: at && Date.to_iso8601(DateTime.to_date(at)),
        flagged:
          e
          |> Map.get(:payload, %{})
          |> get_any(:unused_tools)
          |> List.wrap()
          |> MapSet.new(&{get_any(&1, :actor_id), get_any(&1, :tool_name)})
      }
    end)
    |> Enum.reject(&is_nil(&1.at))
  end

  @spec pair_of(map()) :: pair() | nil
  def pair_of(%{"subject_actor" => a, "subject_tool" => t}) when is_binary(a) and is_binary(t),
    do: {a, t}

  def pair_of(%{"context" => ctx}) when is_binary(ctx) do
    with [_, t] <- Regex.run(~r/tool_name: "([^"]+)"/, ctx),
         [_, a] <- Regex.run(~r/actor_id: "([^"]+)"/, ctx) do
      {a, t}
    else
      _ -> nil
    end
  end

  def pair_of(_), do: nil

  def open_escalation?(item) do
    String.starts_with?(to_string(item["source_id"]), @source_prefix) and
      not AddressBoard.terminal_status?(item["status"])
  end

  def provisional_escalation?(item) do
    String.starts_with?(to_string(item["source_id"]), @source_prefix) and
      AddressBoard.terminal_status?(item["status"]) and item["provisional"] == true
  end

  @spec pair_window(pair(), [map()], pos_integer(), pos_integer()) :: pos_integer()
  def pair_window(pair, history, fast, grace) do
    case longest_recovered_run(pair, history) do
      0 -> min(fast, grace)
      n -> n |> Kernel.*(2) |> max(fast) |> min(grace)
    end
  end

  @doc false
  def longest_recovered_run(pair, history) do
    history
    |> Enum.sort_by(& &1.at, DateTime)
    |> Enum.reduce({nil, 0}, fn s, {gap, best} ->
      cond do
        MapSet.member?(s.flagged, pair) and is_struct(gap, MapSet) ->
          {MapSet.new(), max(best, MapSet.size(gap))}

        MapSet.member?(s.flagged, pair) ->
          {MapSet.new(), best}

        is_struct(gap, MapSet) ->
          {MapSet.put(gap, s.day), best}

        true ->
          {gap, best}
      end
    end)
    |> elem(1)
  end

  @spec review([map()], observation(), [map()], keyword()) :: [map()]
  def review(items, current, history, opts \\ []) do
    grace = Keyword.get(opts, :grace, grace())
    fast = Keyword.get(opts, :fast_grace, fast_grace())

    open =
      items
      |> Enum.filter(&open_escalation?/1)
      |> Enum.map(fn item -> decide(item, pair_of(item), current, history, {grace, fast}) end)

    provisional =
      items
      |> Enum.filter(&provisional_escalation?/1)
      |> Enum.map(fn item -> watch(item, pair_of(item), current, history, grace) end)

    open ++ provisional
  end

  defp watch(item, pair, current, history, grace) do
    basis = Map.put(item, "updated", item["provisional_touched"] || item["created"])

    case decide(basis, pair, current, history, {grace, grace}) do
      %{verdict: :alive} ->
        item
        |> verdict(
          pair,
          :reopened,
          nil,
          nil,
          "SystemSweep escalation closer, #{current.sweep_id} at #{iso(current.at)}: flagged again — " <>
            "#{elem(pair, 0)} still has not invoked #{elem(pair, 1)}. The provisional #{item["status"]} decided " <>
            "#{item["decided_at"]} is withdrawn and this item is open again (the pair was only delayed)."
        )
        |> Map.put(:action, :reopen)

      %{status: status} = final when is_binary(status) ->
        final
        |> Map.put(:verdict, :finalized)
        |> Map.put(:final_verdict, final.verdict)
        |> Map.put(:action, :finalize)
        |> Map.put(:fields, %{"provisional" => false})

      other ->
        other
        |> Map.put(:verdict, :provisional_waiting)
        |> Map.merge(%{status: nil, resolution: nil, action: nil})
    end
  end

  defp decide(item, nil, _current, _history, _graces),
    do:
      verdict(
        item,
        nil,
        :unparseable,
        nil,
        nil,
        "no (actor, tool) pair could be read from the item"
      )

  defp decide(item, {actor, tool} = pair, current, history, graces) do
    last = last_reported(pair, history)

    lead =
      "SystemSweep escalation closer, #{current.sweep_id} at #{iso(current.at)}: "

    last_text =
      if last,
        do: "last reported unused at #{iso(last)}",
        else: "not reported in the sweeps on record"

    cond do
      MapSet.member?(current.flagged, pair) ->
        verdict(
          item,
          pair,
          :alive,
          nil,
          nil,
          "re-detected by #{current.sweep_id} (#{iso(current.at)}): #{actor} still has not invoked #{tool} — " <>
            "kept open while the sweep still sees the gap"
        )

      not MapSet.member?(current.registered, actor) ->
        verdict(
          item,
          pair,
          :actor_gone,
          "superseded",
          lead <>
            "#{actor} is no longer a registered actor, so there is no grant left to prune (#{last_text}).",
          nil
        )

      Map.get(current.visible, actor, []) == [] ->
        verdict(
          item,
          pair,
          :unreadable,
          nil,
          nil,
          "#{actor}'s tool list could not be read by #{current.sweep_id}; nothing decided"
        )

      tool not in Map.get(current.visible, actor, []) ->
        verdict(
          item,
          pair,
          :grant_gone,
          "resolved",
          lead <>
            "#{tool} is no longer visible to #{actor} in the directory — the grant changed, nothing " <>
            "is left to prune (#{last_text}).",
          nil
        )

      true ->
        windowed(item, pair, current, history, last, graces, lead, last_text)
    end
  end

  defp windowed(
         item,
         {actor, tool} = pair,
         current,
         history,
         last,
         {grace, fast},
         lead,
         last_text
       ) do
    touched = touched_day(item)
    days = quiet_days(last, touched, [%{at: current.at, day: day(current.at)} | history])
    since = "#{last_text}#{if touched, do: ", item last touched #{touched}", else: ""}"
    dark? = not MapSet.member?(current.window_actors, actor)
    window = pair_window(pair, history, fast, grace)

    closing =
      cond do
        days >= grace ->
          windowed_close(item, pair, current, days, grace, dark?, lead, since, :final)

        days >= window ->
          windowed_close(item, pair, current, days, grace, dark?, lead, since, :provisional)

        true ->
          nil
      end

    cond do
      is_nil(closing) ->
        verdict(
          item,
          pair,
          if(dark?, do: :dark_waiting, else: :used_waiting),
          nil,
          nil,
          "not re-detected by #{current.sweep_id} (#{if dark?, do: "#{actor} has no tool use in the window, so the sweep cannot measure the pair", else: "#{actor} invoked #{tool} inside the window"}): " <>
            "kept open, #{days} of #{window} sweep-days before a provisional close (final at #{grace}) (#{since})"
        )

      days >= grace or is_nil(closing.status) ->
        closing

      true ->
        %{
          closing
          | resolution:
              closing.resolution <>
                " PROVISIONAL: closed after #{days} sweep-days (this pair's window: #{window}); if a sweep " <>
                "flags the pair again before #{grace} sweep-days have passed, THIS item reopens automatically. " <>
                "Final at #{grace}."
        }
        |> Map.put(:fields, %{
          "provisional" => true,
          "provisional_touched" => touched,
          "provisional_window" => window
        })
    end
  end

  defp windowed_close(item, {actor, tool} = pair, current, days, grace, dark?, lead, since, stage) do
    again = fn sentence -> if stage == :final, do: sentence, else: "" end

    cond do
      dark? ->
        verdict(
          item,
          pair,
          :dark_dropped,
          "dropped",
          lead <>
            "#{actor} has had no tool use inside the sweep's usage window, and the pair has gone unreported for " <>
            "#{days} sweep-days (#{since}; grace #{grace}). The sweep can no longer measure this gap and nothing on " <>
            "the board is waiting on it. Dropped, NOT resolved: the grant still exists unused." <>
            again.(" If #{actor} becomes active and the pair is flagged again, a new item opens."),
          nil
        )

      Map.has_key?(current.used, pair) ->
        verdict(
          item,
          pair,
          :used,
          "resolved",
          lead <>
            "#{actor} invoked #{tool} #{current.used[pair]} time(s) inside the sweep's usage window and the pair has " <>
            "gone unreported for #{days} sweep-days (#{since}; grace #{grace}), so \"never invoked\" no longer holds." <>
            again.(" A later sweep that flags the pair again opens a new item."),
          nil
        )

      true ->
        verdict(
          item,
          pair,
          :unexplained,
          nil,
          nil,
          "#{current.sweep_id} neither flags the pair nor shows a use of it; nothing decided"
        )
    end
  end

  defp verdict(item, pair, v, status, resolution, note),
    do: %{
      id: item["id"],
      pair: pair,
      verdict: v,
      status: status,
      resolution: resolution,
      note: note
    }

  @doc false
  def last_reported(pair, history) do
    history
    |> Enum.filter(&MapSet.member?(&1.flagged, pair))
    |> Enum.map(& &1.at)
    |> Enum.max(DateTime, fn -> nil end)
  end

  @doc false
  def quiet_days(last, touched, sweeps) do
    sweeps
    |> Enum.filter(fn s ->
      (is_nil(last) or DateTime.compare(s.at, last) == :gt) and
        (is_nil(touched) or s.day > touched)
    end)
    |> Enum.map(& &1.day)
    |> Enum.uniq()
    |> length()
  end

  defp touched_day(item) do
    case item["updated"] || item["created"] do
      <<d::binary-size(10), _::binary>> -> d
      _ -> nil
    end
  end

  @spec run(observation(), keyword()) :: map()
  def run(current, opts \\ []) do
    mode = Keyword.get(opts, :mode, mode())

    cond do
      mode == :off ->
        %{mode: :off}

      MapSet.size(current.registered) == 0 or map_size(current.used) == 0 ->
        summary = %{
          "mode" => to_string(mode),
          "sweep_id" => current.sweep_id,
          "skipped" => "unreadable_sweep"
        }

        EventLog.append(@stream, "sweep_escalations_reviewed", summary)
        summary

      true ->
        items = Keyword.get_lazy(opts, :items, &AddressBoard.all/0)

        hist =
          Keyword.get_lazy(opts, :history, fn ->
            history(EventLog.recent("improvement:sweep", 500))
          end)

        decisions = review(items, current, hist, opts)

        applied =
          if mode == :enact, do: Enum.map(decisions, &apply_decision(&1, opts)), else: decisions

        summary = %{
          "mode" => to_string(mode),
          "sweep_id" => current.sweep_id,
          "by_verdict" => applied |> Enum.frequencies_by(&to_string(&1.verdict)),
          "decided" =>
            applied
            |> Enum.filter(& &1.status)
            |> Enum.map(
              &%{
                "id" => &1.id,
                "status" => &1.status,
                "verdict" => to_string(&1.verdict),
                "written" => Map.get(&1, :written),
                "provisional" => provisional_decision?(&1)
              }
            ),
          "reopened" => applied |> Enum.filter(&(&1.verdict == :reopened)) |> Enum.map(& &1.id),
          "finalized" => applied |> Enum.filter(&(&1.verdict == :finalized)) |> Enum.map(& &1.id)
        }

        EventLog.append(@stream, "sweep_escalations_reviewed", summary)

        Logger.info(
          "[sweep_escalation_closer] #{current.sweep_id} #{mode}: #{inspect(summary["by_verdict"])}"
        )

        summary
    end
  rescue
    e ->
      Logger.warning("[sweep_escalation_closer] run failed: #{Exception.message(e)}")
      %{error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[sweep_escalation_closer] run exited: #{inspect(reason)}")
      %{error: inspect(reason)}
  end

  defp apply_decision(%{action: :reopen, id: id, note: note} = d, opts) do
    reopen = Keyword.get(opts, :reopen_fn, &AddressBoard.reopen_provisional/2)
    Map.put(d, :written, reopen.(id, note) == :ok)
  end

  defp apply_decision(
         %{action: :finalize, id: id, status: status, resolution: resolution} = d,
         opts
       ) do
    decide = Keyword.get(opts, :decide_fn, &AddressBoard.record_decision/3)
    fields = %{"resolution" => resolution, "decided_by" => @decider, "provisional" => false}
    Map.put(d, :written, decide.(id, status, fields) == :ok)
  end

  defp apply_decision(%{action: nil, verdict: :provisional_waiting} = d, _opts), do: d

  defp apply_decision(%{status: nil, note: note, id: id} = d, opts) when is_binary(note) do
    annotate = Keyword.get(opts, :annotate_fn, &AddressBoard.annotate/3)
    annotate.(id, "sweep_check", note)
    d
  end

  defp apply_decision(%{status: status, resolution: resolution, id: id} = d, opts)
       when is_binary(status) do
    decide = Keyword.get(opts, :decide_fn, &AddressBoard.record_decision/3)

    fields =
      Map.merge(%{"resolution" => resolution, "decided_by" => @decider}, Map.get(d, :fields, %{}))

    Map.put(d, :written, decide.(id, status, fields) == :ok)
  end

  defp apply_decision(d, _opts), do: d

  defp provisional_decision?(d), do: match?(%{fields: %{"provisional" => true}}, d)

  defp get(%{payload: p}, key) when is_map(p),
    do: Map.get(p, key) || Map.get(p, String.to_atom(key))

  defp get(_, _), do: nil

  defp get_any(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp get_any(_, _), do: nil

  defp to_dt(%DateTime{} = dt), do: dt
  defp to_dt(%NaiveDateTime{} = n), do: DateTime.from_naive!(n, "Etc/UTC")

  defp to_dt(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp to_dt(_), do: nil

  defp day(%DateTime{} = dt), do: Date.to_iso8601(DateTime.to_date(dt))

  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp iso(other), do: to_string(other)
end
