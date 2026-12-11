# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.StandingEscalation do
  @moduledoc """
  Decides whether a recurring mandate use should become a standing privilege grant. It reads
  governance and mandate event rows, groups granted petitions and audited bypasses by holder
  and action, and counts them over a 60-day window. A holder qualifies only when those
  occasions fall on enough distinct days across a long enough span, are not outnumbered by
  rejected petitions, and are not already covered by an active grant. It also derives peak
  call rates for an expected-rate limit.
  - rule/0 and rule_text/0 expose the thresholds and window.
  - assess/4 returns the evidence map, with eligibility and the reasons for any refusal.
  - load_rows/0 reads recent governance events and returns an empty list on failure.
  - propose/3 files a standing grant only when assess/4 reports eligibility.
  - standing_tier/2 raises an action's strength to at least strong.
  """

  require Logger

  alias Crane.EventLog
  alias Crane.Mandate.{PrivilegeGrant, PrivilegeRegistry, Privilege, Strength}
  alias Crane.Tool.Lock

  @window_days 60
  @min_occasions 3
  @min_days 3
  @min_span_days 7
  @read_rows 5_000

  def rule,
    do: %{
      window_days: @window_days,
      min_occasions: @min_occasions,
      min_days: @min_days,
      min_span_days: @min_span_days
    }

  def rule_text,
    do:
      "#{@min_occasions} occasions (granted petitions, or jobs with an audited bypass) on #{@min_days} distinct days, " <>
        "spanning #{@min_span_days}+ days, inside #{@window_days} days"

  @spec standing_tier(String.t(), map()) :: atom()
  def standing_tier(action, instance) when is_binary(action) and is_map(instance) do
    ordinary = Strength.for_action(action, instance)
    if Strength.rank(ordinary) > Strength.rank(:strong), do: ordinary, else: :strong
  end

  @spec rows_from_events([map()]) :: [map()]
  def rows_from_events(events) when is_list(events) do
    events = Enum.map(events, &normalise_event/1) |> Enum.reject(&is_nil/1)

    resolved =
      for %{type: "pipeline_resolved", payload: p} <- events, into: %{} do
        {p["id"], p["result"]}
      end

    petitions =
      for %{type: "pipeline_proposed", payload: %{"kind" => "mandate"} = p, at: at} <- events do
        subject = p["subject"] || %{}

        type =
          case Map.get(resolved, p["id"]) do
            "passed" -> :granted_petition
            "rejected" -> :rejected_petition
            _ -> :open_petition
          end

        %{
          type: type,
          holder: subject["holder"],
          action: subject["action"],
          at: at,
          job: subject["cycle_ref"],
          pipeline: p["id"],
          channel: nil,
          instance: decode_instance(subject["instance"])
        }
      end

    bypasses =
      for %{type: "mandate_authority_bypass", payload: p, at: at} <- events do
        %{
          type: :bypass,
          holder: p["principal"] || p["authority"],
          action: p["action"],
          at: at,
          job: p["job"],
          pipeline: nil,
          channel: p["channel"],
          instance: decode_instance(p["instance"])
        }
      end

    petitions ++ bypasses
  end

  defp normalise_event(%{type: t, payload: p} = e) when is_binary(t) and is_map(p),
    do: %{type: t, payload: stringify(p), at: parse_at(e[:inserted_at] || e[:at] || p["at"])}

  defp normalise_event(%{"event_type" => t, "data" => p} = e) when is_map(p),
    do: %{type: t, payload: stringify(p), at: parse_at(e["created_at"])}

  defp normalise_event(_), do: nil

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)

  defp decode_instance(m) when is_map(m), do: stringify(m)

  defp decode_instance(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp decode_instance(_), do: %{}

  @spec load_rows() :: [map()]
  def load_rows do
    gov = EventLog.recent("governance", @read_rows)
    man = EventLog.recent(Crane.Mandate.Registry.stream(), @read_rows)

    for {name, rows} <- [{"governance", gov}, {"governance:mandate", man}],
        length(rows) >= @read_rows do
      Logger.warning(
        "[standing-escalation] #{name} read hit its #{@read_rows}-row cap: evidence older than the cap is not counted"
      )
    end

    (gov ++ man)
    |> rows_from_events()
  rescue
    e ->
      Crane.FailSoft.record("standing_escalation.load_rows", e)
      []
  end

  @spec assess(String.t() | nil, String.t(), map() | nil, keyword()) :: map()
  def assess(holder, action, instance \\ nil, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    rows = Keyword.get_lazy(opts, :rows, &load_rows/0)
    privileges = Keyword.get_lazy(opts, :privileges, fn -> safe_privileges() end)
    since = DateTime.add(now, -@window_days * 86_400, :second)

    pair =
      Enum.filter(
        rows,
        &(&1.holder == holder and &1.action == action and &1.at &&
            DateTime.compare(&1.at, now) != :gt)
      )

    in_window = Enum.filter(pair, &(DateTime.compare(&1.at, since) != :lt))

    fits? = fn r ->
      is_nil(instance) or instance == %{} or Lock.pattern_matches?(instance, r.instance)
    end

    occasions = occasions(Enum.filter(in_window, fits?))
    outside_instance = occasions(Enum.reject(in_window, fits?))
    days = occasions |> Enum.map(&DateTime.to_date(&1.at)) |> Enum.uniq() |> Enum.sort(Date)

    span =
      case days do
        [] -> 0
        _ -> Date.diff(List.last(days), hd(days))
      end

    granted = Enum.count(in_window, &(&1.type == :granted_petition))
    rejected = Enum.count(in_window, &(&1.type == :rejected_petition))
    open = Enum.count(in_window, &(&1.type == :open_petition))

    covered = admitting_grants(holder, action, occasions, privileges)
    role = role_held_by(holder, action, privileges)

    reasons =
      []
      |> add_if(
        holder in [nil, "", "unattributed", "unknown"],
        "no attributable holder: a standing grant needs a principal"
      )
      |> add_if(
        is_binary(holder) and Crane.Governance.Protected.principal?(holder),
        "#{holder} is a protected principal: its own acts need no grant"
      )
      |> add_if(
        length(occasions) < @min_occasions,
        "#{length(occasions)} occasion(s) in #{@window_days} days; needs #{@min_occasions}"
      )
      |> add_if(
        length(days) < @min_days,
        "#{length(days)} distinct day(s); needs #{@min_days}. A one-night burst is one plan, not a role"
      )
      |> add_if(span < @min_span_days, "spans #{span} day(s); needs #{@min_span_days}")
      |> add_if(
        rejected > granted,
        "contested: #{rejected} rejected vs #{granted} granted petition(s) in the window"
      )
      |> add_if(
        occasions != [] and covered.all_covered,
        "already covered: #{Enum.join(covered.by, ", ")} admits every evidenced use — nothing to escalate"
      )

    %{
      holder: holder,
      action: action,
      instance: instance,
      eligible: reasons == [],
      reasons: Enum.reverse(reasons),
      rule: rule(),
      rule_text: rule_text(),
      occasions: length(occasions),
      distinct_days: length(days),
      days: Enum.map(days, &Date.to_iso8601/1),
      span_days: span,
      first: occasions |> Enum.map(& &1.at) |> Enum.min(DateTime, fn -> nil end) |> iso(),
      last: occasions |> Enum.map(& &1.at) |> Enum.max(DateTime, fn -> nil end) |> iso(),
      jobs: occasions |> Enum.map(& &1.key) |> Enum.uniq(),
      by_type:
        occasions |> Enum.frequencies_by(& &1.type) |> Map.new(fn {k, v} -> {to_string(k), v} end),
      petitions_in_window: %{granted: granted, rejected: rejected, open_or_withdrawn: open},
      rows_in_window: length(in_window),
      outside_instance: length(outside_instance),
      admitting_grants: covered.by,
      uncovered_occasions: covered.uncovered,
      role_held_by: role,
      peak: peak(Enum.filter(in_window, fits?))
    }
  end

  defp occasions(rows) do
    granted =
      for %{type: :granted_petition} = r <- rows,
          do: %{
            key: r.pipeline,
            type: :granted_petition,
            at: r.at,
            instance: r.instance,
            channel: r.channel
          }

    bypass =
      rows
      |> Enum.filter(&(&1.type == :bypass))
      |> Enum.group_by(&(&1.job || "no-job:" <> DateTime.to_iso8601(&1.at)))
      |> Enum.map(fn {job, rs} ->
        first = Enum.min_by(rs, & &1.at, DateTime)

        %{
          key: job,
          type: :bypass,
          at: first.at,
          instance: first.instance,
          channel: first.channel,
          instances: Enum.map(rs, & &1.instance)
        }
      end)

    Enum.sort_by(granted ++ bypass, & &1.at, DateTime)
  end

  defp admitting_grants(holder, action, occasions, privileges) do
    {covered, uncovered} =
      Enum.split_with(occasions, fn o ->
        Enum.all?(Map.get(o, :instances, [o.instance]), fn inst ->
          Enum.any?(privileges, &covers?(&1, holder, action, inst, o.channel))
        end)
      end)

    by =
      for p <- privileges,
          o <- covered,
          covers?(p, holder, action, o.instance, o.channel),
          uniq: true,
          do: p.id

    %{all_covered: occasions != [] and uncovered == [], by: by, uncovered: length(uncovered)}
  end

  defp covers?(%Privilege{} = p, holder, action, instance, channel) do
    is_binary(holder) and Privilege.active?(p) and Privilege.held_by?(p, holder) and
      Privilege.fits?(p, action, instance) and Privilege.applies_on?(p, channel)
  rescue
    _ -> false
  end

  defp role_held_by(holder, action, privileges) do
    for %Privilege{} = p <- privileges,
        Privilege.active?(p),
        p.action == action,
        p.holder != holder,
        not Privilege.wildcard?(p),
        uniq: true,
        do: p.holder
  end

  defp peak(rows) do
    calls =
      Enum.uniq_by(
        rows,
        &{&1.job, &1.pipeline, DateTime.truncate(&1.at, :second) |> DateTime.to_unix()}
      )

    by = fn bucket ->
      calls |> Enum.frequencies_by(bucket) |> Map.values() |> Enum.max(fn -> 0 end)
    end

    %{
      calls: length(calls),
      per_hour: by.(&div(DateTime.to_unix(&1.at), 3_600)),
      per_day: by.(&DateTime.to_date(&1.at))
    }
  end

  @spec expected_rate_from(map()) :: [map()]
  def expected_rate_from(%{peak: %{per_hour: h, per_day: d}}),
    do: [%{window_s: 3_600, max: max(3, 2 * h)}, %{window_s: 86_400, max: max(6, 2 * d)}]

  @spec propose(map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose(attrs, proposed_by, opts \\ []) when is_map(attrs) and is_binary(proposed_by) do
    attrs = Map.new(attrs, fn {k, v} -> {to_atom_key(k), v} end)
    holder = attrs[:holder]
    action = attrs[:action]
    instance = attrs[:instance] || %{}

    cond do
      is_nil(attrs[:purpose]) ->
        {:error,
         {:purpose_required,
          "name the greater task this standing grant serves (board_item, initiative) or `role`"}}

      not is_binary(holder) or not is_binary(action) ->
        {:error, {:bad_attrs, "holder and action are required"}}

      true ->
        evidence = assess(holder, action, instance, opts)

        if evidence.eligible do
          grant =
            attrs
            |> Map.put(:audit, true)
            |> Map.put(:kind, :standing)
            |> Map.put_new(:expected_rate, expected_rate_from(evidence))
            |> Map.put_new(
              :note,
              "STANDING by escalation: #{evidence.occasions} occasions on #{evidence.distinct_days} days " <>
                "(#{evidence.first} → #{evidence.last}); purpose #{inspect(attrs[:purpose])}"
            )

          PrivilegeGrant.propose(grant, proposed_by,
            tier: standing_tier(action, instance),
            require_roster: true,
            evidence: ballot_evidence(evidence),
            rationale:
              Keyword.get(
                opts,
                :rationale,
                "recurring mandate escalated to standing: " <> rule_text()
              ),
            server: Keyword.get(opts, :server, Crane.Governance.PipelineServer)
          )
        else
          {:error, {:insufficient_evidence, evidence}}
        end
    end
  end

  def ballot_evidence(ev) do
    ev
    |> Map.take([
      :occasions,
      :distinct_days,
      :days,
      :span_days,
      :first,
      :last,
      :jobs,
      :by_type,
      :petitions_in_window,
      :admitting_grants,
      :role_held_by,
      :peak,
      :rule_text
    ])
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
  end

  defp safe_privileges do
    PrivilegeRegistry.list(status: :active)
  rescue
    e ->
      Crane.FailSoft.record("standing_escalation.safe_privileges", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("standing_escalation.safe_privileges", {:exit, reason})
      []
  end

  defp add_if(acc, true, reason), do: [reason | acc]
  defp add_if(acc, _, _), do: acc

  defp iso(nil), do: nil
  defp iso(%DateTime{} = t), do: DateTime.to_iso8601(t)

  defp parse_at(%DateTime{} = t), do: t
  defp parse_at(%NaiveDateTime{} = t), do: DateTime.from_naive!(t, "Etc/UTC")

  defp parse_at(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} ->
        t

      _ ->
        case DateTime.from_iso8601(String.replace(s, " ", "T") |> fix_offset()) do
          {:ok, t, _} -> t
          _ -> nil
        end
    end
  end

  defp parse_at(_), do: nil

  defp fix_offset(s), do: if(Regex.match?(~r/[+-]\d\d$/, s), do: s <> ":00", else: s)

  defp to_atom_key(k) when is_atom(k), do: k
  defp to_atom_key(k) when is_binary(k), do: String.to_existing_atom(k)
end
