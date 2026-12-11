# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace.Activation do
  @moduledoc """
  Evaluates which actor should take up a trace and records the result as an offer. It computes
  the trace's stimulus, gathers candidate actors from ordered tiers (addressed, interest,
  learned, neighbourhood, discovery, owners, closers, orchestrator), and excludes ineligible
  actors with a recorded reason. Candidates that fire against their threshold are considered,
  the lowest-threshold tier is selected, and one actor is drawn from it, weighted by trail
  counts. Probe traces yield an offer with no candidates. A fingerprint of an offer can be
  computed for comparison.
  - evaluate/2: builds the offer; souls, theta, trail, discovery, learned, owner, closer and
    draw functions can be injected through opts.
  - weighted_pick/3: selects a row by weight given a uniform sample.
  - interest_holders/2: lists actor ids whose interests match a trace kind.
  - default_discovery/1: resolves trace text through discovery with a limit of five.
  - fingerprint/1: hashes candidates, exclusions, chosen tier and probe flag.
  """

  alias Crane.Trace

  @type offer :: %{
          trace_id: String.t(),
          kind: String.t(),
          key: String.t(),
          s: float(),
          probe: boolean(),
          candidates: [map()],
          excluded: [map()],
          tiers_empty: [atom()],
          chosen: String.t() | nil,
          chosen_tier: atom() | nil,
          at: String.t()
        }

  @spec evaluate(Trace.t(), keyword()) :: offer()
  def evaluate(trace, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    s = Trace.stimulus(trace, now)

    base = %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      s: s,
      probe: trace.probe == true,
      at: DateTime.to_iso8601(now)
    }

    if trace.probe == true do
      Map.merge(base, %{
        candidates: [],
        excluded: [],
        tiers_empty: Trace.tiers(),
        chosen: nil,
        chosen_tier: nil
      })
    else
      souls = Keyword.get(opts, :souls_fn, &default_souls/0).()
      by_id = Map.new(souls, &{Trace.field(&1, :id), &1})

      theta_fn =
        Keyword.get(opts, :theta_fn, fn _actor, _kind, tier -> Trace.theta_seed(tier) end)

      trail_fn = Keyword.get(opts, :trail_fn, &default_trail/2)
      verdict = search(trace, Keyword.get(opts, :discovery_fn, &default_discovery/1))

      tiered =
        [
          {:addressed,
           Enum.uniq(List.wrap(trace.candidates) ++ List.wrap(Trace.own_actor(trace)))},
          {:interest, interest_holders(souls, trace.kind)},
          {:learned,
           learned_holders(trace.kind, Keyword.get(opts, :learned_fn, &default_learned/1), by_id)},
          {:neighbourhood, neighbourhood_holders(trace, verdict, by_id)},
          {:discovery,
           Enum.uniq(
             discovery_holders(verdict, by_id) ++
               owner_holders(trace.kind, Keyword.get(opts, :owner_fn, &default_owners/1), by_id)
           )},
          {:closer,
           Keyword.get(opts, :closers, Trace.closers()) |> Enum.filter(&is_map_key(by_id, &1))},
          {:orchestrator, []}
        ]

      {candidates, excluded, _seen} =
        Enum.reduce(tiered, {[], [], MapSet.new()}, fn {tier, ids}, acc ->
          Enum.reduce(ids, acc, fn id, {cands, excl, seen} ->
            cond do
              MapSet.member?(seen, id) ->
                {cands, excl, seen}

              true ->
                soul = Map.get(by_id, id)

                case Trace.ineligible_reason(soul, trace) do
                  nil ->
                    theta = theta_fn.(id, trace.kind, tier)
                    row = %{actor: id, tier: tier, theta: theta, fires: Trace.fires?(s, theta)}
                    {[row | cands], excl, MapSet.put(seen, id)}

                  reason ->
                    {cands, [%{actor: id, tier: tier, reason: reason} | excl],
                     MapSet.put(seen, id)}
                end
            end
          end)
        end)

      candidates = Enum.reverse(candidates)
      excluded = Enum.reverse(excluded)
      tiers_empty = for {tier, ids} <- tiered, ids == [], do: tier

      firing = Enum.filter(candidates, & &1.fires)

      chosen =
        case firing do
          [] ->
            nil

          _ ->
            lowest = firing |> Enum.map(& &1.theta) |> Enum.min()
            tier_set = Enum.filter(firing, &(&1.theta == lowest))

            Keyword.get(opts, :draw_fn, fn rows -> draw(rows, trail_fn, trace.kind) end).(
              tier_set
            )
        end

      Map.merge(base, %{
        candidates: candidates,
        excluded: excluded,
        tiers_empty: tiers_empty,
        chosen: chosen && chosen.actor,
        chosen_tier: chosen && chosen.tier
      })
    end
  end

  defp draw([one], _trail_fn, _kind), do: one

  defp draw(rows, trail_fn, kind) do
    weights = Enum.map(rows, &(safe_trail(trail_fn, &1.actor, kind) + 1))
    weighted_pick(rows, weights, :rand.uniform())
  end

  @spec weighted_pick([map()], [number()], float()) :: map()
  def weighted_pick([one], _ws, _u), do: one

  def weighted_pick(rows, weights, u) do
    total = Enum.sum(weights)
    target = u * total

    rows
    |> Enum.zip(weights)
    |> Enum.reduce_while(0.0, fn {row, w}, acc ->
      if acc + w > target, do: {:halt, {:picked, row}}, else: {:cont, acc + w}
    end)
    |> case do
      {:picked, row} -> row
      _ -> List.last(rows)
    end
  end

  defp safe_trail(trail_fn, actor, kind) do
    case trail_fn.(actor, kind) do
      n when is_number(n) and n > 0 -> n
      _ -> 0
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_activation.safe_trail", e)
      0
  end

  defp default_trail(actor, kind), do: Crane.Trace.Router.trail(actor, kind)

  defp default_learned(kind), do: Crane.Trace.Router.learned(kind)

  defp learned_holders(kind, learned_fn, by_id) do
    learned_fn.(kind) |> List.wrap() |> Enum.filter(&is_map_key(by_id, &1)) |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("trace_activation.learned", e)
      []
  end

  defp neighbourhood_holders(trace, verdict, by_id) do
    found = MapSet.new(actor_hits(verdict, by_id))

    trace.detected_by
    |> Enum.flat_map(fn d ->
      (by_id |> Map.get(d) |> Trace.field(:neighborhood) || []) |> List.wrap()
    end)
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
    |> Enum.filter(&MapSet.member?(found, &1))
  rescue
    e ->
      Crane.FailSoft.record("trace_activation.neighbourhood", e)
      []
  end

  defp owner_holders(kind, owner_fn, by_id) do
    owner_fn.(kind) |> List.wrap() |> Enum.filter(&(is_binary(&1) and is_map_key(by_id, &1)))
  rescue
    e ->
      Crane.FailSoft.record("trace_activation.owners", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_activation.owners", {:exit, reason})
      []
  end

  defp default_owners("gap:" <> sub) do
    Crane.Needs.GapNotice.owner_capability_list(sub)
    |> Enum.filter(&is_binary/1)
    |> Enum.flat_map(fn cap ->
      cap |> Crane.ExpertiseDirectoryServer.who_knows() |> Enum.map(&to_string(&1[:id]))
    end)
    |> Enum.uniq()
  end

  defp default_owners(_kind), do: []

  defp search(%{text: text}, discovery_fn) when is_binary(text) and text != "" do
    discovery_fn.(text)
  rescue
    e ->
      Crane.FailSoft.record("trace_activation.discovery", e)
      nil
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_activation.discovery", {:exit, reason})
      nil
  end

  defp search(_trace, _fn), do: nil

  defp actor_hits({:confident, %{kind: :actor, id: id}, _how, _meta}, by_id)
       when is_map_key(by_id, id),
       do: [id]

  defp actor_hits({:candidates, list, _meta}, by_id) when is_list(list) do
    for %{kind: :actor, id: id} <- list, is_map_key(by_id, id), do: id
  end

  defp actor_hits(_, _), do: []

  @spec interest_holders([map()], String.t()) :: [String.t()]
  def interest_holders(souls, kind) do
    souls
    |> Enum.filter(fn soul -> Trace.interested?(Trace.interests(soul), kind) end)
    |> Enum.map(&Trace.field(&1, :id))
    |> Enum.filter(&is_binary/1)
    |> Enum.sort()
  end

  defp discovery_holders({:confident, %{kind: :actor, id: id}, _how, _meta}, by_id)
       when is_map_key(by_id, id),
       do: [id]

  defp discovery_holders(_verdict, _by_id), do: []

  defp default_souls do
    Crane.ExpertiseDirectoryServer.list_actors()
    |> Enum.map(&Crane.ExpertiseDirectoryServer.get_soul(&1.id))
    |> Enum.reject(&is_nil/1)
  rescue
    e ->
      Crane.FailSoft.record("trace_activation.souls", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_activation.souls", {:exit, reason})
      []
  end

  def default_discovery(text), do: Crane.Discovery.resolve(text, limit: 5)

  @spec fingerprint(offer()) :: integer()
  def fingerprint(offer) do
    :erlang.phash2({
      Enum.map(offer.candidates, &{&1.actor, &1.tier, &1.fires}),
      Enum.map(offer.excluded, &{&1.actor, &1.reason}),
      offer.chosen_tier,
      offer.probe
    })
  end
end
