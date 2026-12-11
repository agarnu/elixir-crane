# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.SweepTicks do
  @moduledoc """
  Runs the periodic sweep ticks for the improvement subsystem and records the results of each
  cycle. It holds the registry of tick functions, each tagged with an input kind (:continuous,
  :sparse, or :none) and an optional stall threshold in hours. Each cycle classifies every
  tick's outcome (ok, idle, error, off, or unreported), tracks how long a tick has been idle
  or failing across cycles, and appends one cycle record to the event log. Alerts are derived
  from those records, and health summaries are read back from the most recent recorded cycle.
  - ticks/0: the registry of tick functions with their input kind and stall threshold
  - run_cycle/2: runs all ticks, appends one record to the event log, and logs any alerts
  - run_one/1: runs a single tick and classifies its result
  - health/1: reports the state of the latest recorded cycle (ok, stale, unreadable, or
    no_cycle_recorded)
  - degraded_reasons/2: converts a health summary into reason strings
  """

  require Logger

  alias Crane.EventLog

  @stream "improvement:sweep_ticks"
  @event "sweep_ticks_ran"
  @stale_after_s round(2.5 * 3600)

  @type input :: :continuous | :sparse | :none

  @spec ticks() :: [
          %{id: String.t(), run: (-> term()), input: input(), stall_after_h: pos_integer() | nil}
        ]
  def ticks do
    [
      tick("soul_patch_backstops", &Crane.Governance.SoulPatch.tick/0, :none),
      tick("petition_board_closer", &Crane.Mandate.Petition.tick/0, :sparse),
      tick("petition_reminders", &Crane.Mandate.PetitionReminder.tick/0, :sparse),
      tick(
        "n5_traversal_shapes",
        &Crane.Improvement.TraversalShapeExtractor.tick/0,
        :continuous,
        6
      ),
      tick("routine_shapes", &Crane.Improvement.RoutineShapes.tick/0, :continuous, 6),
      tick("routine_profile", &Crane.Improvement.RoutineProfile.tick/0, :continuous, 6),
      tick("request_history", &Crane.Improvement.RequestHistory.tick/0, :continuous, 6),
      tick("routine_tier_audit", &Crane.Improvement.RoutineTier.tick/0, :sparse),
      tick("experiments", &Crane.Experiment.tick/0, :sparse),
      tick("decompose_sweep", &Crane.Orchestrator.DecomposeSweep.tick/0, :none),
      tick("council_watch", &Crane.Orchestrator.CouncilWatch.tick/0, :none),
      tick("compromise_bridge", &Crane.Orchestrator.CompromiseBridge.tick/0, :none),
      tick("group_leadership", &Crane.Governance.GroupLeadership.tick/0, :none),
      tick("work_completion", &Crane.Governance.WorkCompletion.tick/0, :sparse),
      tick("group_rescope", &Crane.Governance.GroupRescope.tick/0, :none),
      tick("graph_patch", &Crane.Governance.GraphPatch.tick/0, :sparse),
      tick("privilege_grant", &Crane.Mandate.PrivilegeGrant.tick/0, :none),
      tick("privilege_derogation", &Crane.Mandate.StandingDerogation.tick/0, :none),
      tick("standing_review", &Crane.Mandate.StandingReview.tick/0, :sparse),
      tick("override_review", &Crane.Governance.OverrideReview.tick/0, :sparse),
      tick("data_store_access", &Crane.DataStore.Access.tick/0, :sparse),
      tick("spawn_proposal", &Crane.Governance.SpawnProposal.tick/0, :sparse),
      tick("inquiry_expiry", &Crane.InquiryServer.tick/0, :none),
      tick("soul_upstream_sync", &Crane.SoulUpstream.tick/0, :continuous, 3),
      tick("agency_tally", &Crane.Governance.AgencyTally.tick/0, :sparse),
      tick("wake", &Crane.Governance.Wake.tick/0, :sparse),
      tick("health_gate_reinstatement", &Crane.Vendor.HealthGate.tick/0, :sparse),
      tick("fail_soft_snapshot", &Crane.FailSoft.tick/0, :sparse),
      tick("claim_census", &Crane.Improvement.ClaimCensus.tick/0, :sparse),
      tick("trace_router", &Crane.Trace.Router.tick/0, :sparse),
      tick("evolution_ledger", &Crane.Evolution.Ledger.tick/0, :sparse),
      tick("conversation_ledger_stale", &Crane.Channels.ConversationLedger.Stale.tick/0, :sparse),
      tick("audit_followup", &Crane.Improvement.AuditFollowup.tick/0, :sparse),
      tick("self_review", &Crane.Evolution.SelfReview.tick/0, :sparse),
      tick("code_reader_battery", &Crane.Code.ReaderBattery.tick/0, :sparse),
      tick("code_judge", &Crane.Code.Judge.tick/0, :sparse),
      tick("code_ladder", &Crane.Governance.CodeProposal.ladder_tick/0, :sparse)
    ]
  end

  defp tick(id, run, input, stall_after_h \\ nil),
    do: %{id: id, run: run, input: input, stall_after_h: stall_after_h}

  @spec run_cycle(map(), keyword()) :: {map(), map()}
  def run_cycle(marks, opts \\ []) do
    ticks = Keyword.get(opts, :ticks, ticks())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    append = Keyword.get(opts, :append, &EventLog.append/3)
    t0 = System.monotonic_time(:millisecond)

    rows = Enum.map(ticks, &run_one/1)
    {record, marks} = build_record(rows, ticks, marks, now)
    record = Map.put(record, :ms, System.monotonic_time(:millisecond) - t0)

    try do
      append.(@stream, @event, record)
    rescue
      e -> Logger.warning("[sweep_ticks] record append failed: #{Exception.message(e)}")
    catch
      :exit, reason -> Logger.warning("[sweep_ticks] record append exited: #{inspect(reason)}")
    end

    if record.alerts != [] do
      Logger.warning(
        "[sweep_ticks] #{length(record.alerts)} alert(s): " <>
          Enum.map_join(record.alerts, ", ", &"#{&1.id} #{&1.kind}")
      )
    end

    {record, marks}
  end

  @spec run_one(map()) :: map()
  def run_one(%{id: id, run: run}) do
    t0 = System.monotonic_time(:millisecond)

    result =
      try do
        run.()
      rescue
        e -> {:escaped, Exception.message(e)}
      catch
        kind, reason -> {:escaped, "#{kind}: #{inspect(reason)}"}
      end

    result
    |> classify()
    |> Map.merge(%{id: id, ms: System.monotonic_time(:millisecond) - t0})
  end

  @spec classify(term()) :: map()
  def classify({:escaped, msg}),
    do: %{outcome: "error", examined: nil, error: "escaped: " <> clip(msg), detail: %{}}

  def classify(%{} = result) do
    detail = detail(result)

    cond do
      result[:error] not in [nil, false] ->
        %{
          outcome: "error",
          examined: int(result[:examined]),
          error: clip(to_string_safe(result[:error])),
          detail: detail
        }

      result[:disabled] != nil ->
        %{outcome: "off", examined: int(result[:examined]), error: nil, detail: detail}

      is_integer(result[:examined]) and result[:examined] > 0 ->
        %{outcome: "ok", examined: result[:examined], error: nil, detail: detail}

      result[:examined] == 0 ->
        %{outcome: "idle", examined: 0, error: nil, detail: detail}

      true ->
        %{outcome: "unreported", examined: nil, error: nil, detail: detail}
    end
  end

  def classify(other),
    do: %{
      outcome: "unreported",
      examined: nil,
      error: nil,
      detail: %{returned: clip(inspect(other))}
    }

  @spec build_record([map()], [map()], map(), DateTime.t()) :: {map(), map()}
  def build_record(rows, ticks, marks, now) do
    by_id = Map.new(ticks, &{&1.id, &1})
    now_iso = DateTime.to_iso8601(now)

    {rows, marks} =
      Enum.map_reduce(rows, %{}, fn row, acc ->
        tick = Map.get(by_id, row.id, %{input: :sparse, stall_after_h: nil})
        prior = mark(marks, row.id)

        mark = %{
          idle_since: if(row.outcome == "idle", do: prior.idle_since || now_iso),
          failing_since: if(row.outcome == "error", do: prior.failing_since || now_iso)
        }

        row =
          row
          |> Map.merge(mark)
          |> Map.put(:input, to_string(tick.input))
          |> Map.put(:stall_after_h, tick.stall_after_h)

        {row, Map.put(acc, row.id, mark)}
      end)

    alerts = Enum.flat_map(rows, &alert(&1, now))

    {%{ticks: rows, alerts: alerts, counts: Enum.frequencies_by(rows, & &1.outcome)}, marks}
  end

  defp alert(%{outcome: "error"} = row, _now),
    do: [%{id: row.id, kind: "error", since: row.failing_since, error: row.error}]

  defp alert(%{outcome: "unreported"} = row, _now),
    do: [%{id: row.id, kind: "unreported", since: nil, error: nil}]

  defp alert(
         %{outcome: "idle", input: "continuous", stall_after_h: h, idle_since: since} = row,
         now
       )
       when is_integer(h) do
    case DateTime.from_iso8601(since) do
      {:ok, dt, _} ->
        if DateTime.diff(now, dt, :second) >= h * 3600,
          do: [%{id: row.id, kind: "stalled", since: since, error: nil}],
          else: []

      _ ->
        []
    end
  end

  defp alert(_row, _now), do: []

  defp mark(marks, id) do
    m = Map.get(marks, id) || %{}

    %{
      idle_since: Map.get(m, :idle_since) || Map.get(m, "idle_since"),
      failing_since: Map.get(m, :failing_since) || Map.get(m, "failing_since")
    }
  end

  @spec replay_marks() :: map()
  def replay_marks do
    case EventLog.fetch(@stream, 1) do
      {:ok, [%{payload: payload} | _], _} -> marks_from(payload)
      _ -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("sweep_ticks.replay_marks", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("sweep_ticks.replay_marks", {:exit, reason})
      %{}
  end

  @doc false
  def marks_from(payload) do
    payload
    |> get(:ticks, [])
    |> Map.new(fn row ->
      {get(row, :id),
       %{idle_since: get(row, :idle_since), failing_since: get(row, :failing_since)}}
    end)
  end

  @spec health(keyword()) :: map()
  def health(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    boot_at = Keyword.get_lazy(opts, :boot_at, &Crane.Runtime.Clock.boot_at/0)
    fetch = Keyword.get(opts, :fetch, fn -> EventLog.fetch(@stream, 1) end)

    case fetch.() do
      {:ok, [%{payload: payload, at: at} | _], _} ->
        age = if match?(%DateTime{}, at), do: DateTime.diff(now, at, :second)
        ticks = get(payload, :ticks, [])

        %{
          state: if(is_integer(age) and age > @stale_after_s, do: "stale", else: "ok"),
          last_cycle_at: at,
          age_s: age,
          this_boot: not (match?(%DateTime{}, at) and DateTime.compare(at, boot_at) == :lt),
          alerts: get(payload, :alerts, []),
          counts: get(payload, :counts, %{}),
          idle_by_input:
            ticks
            |> Enum.filter(&(get(&1, :outcome) == "idle"))
            |> Enum.frequencies_by(&get(&1, :input))
        }

      {:ok, [], _} ->
        %{state: "no_cycle_recorded", last_cycle_at: nil, age_s: nil, alerts: [], counts: %{}}

      {:error, reason} ->
        %{state: "unreadable", error: inspect(reason), alerts: [], counts: %{}}
    end
  rescue
    e -> %{state: "unreadable", error: Exception.message(e), alerts: [], counts: %{}}
  catch
    :exit, reason -> %{state: "unreadable", error: inspect(reason), alerts: [], counts: %{}}
  end

  @spec degraded_reasons(map(), non_neg_integer()) :: [String.t()]
  def degraded_reasons(%{this_boot: false}, uptime_s) do
    if uptime_s > @stale_after_s, do: ["sweep_ticks_no_cycle_since_boot"], else: []
  end

  def degraded_reasons(health, uptime_s) do
    state =
      case health[:state] do
        "stale" -> ["sweep_ticks_stale (last cycle #{div(health.age_s, 60)} min ago)"]
        "unreadable" -> ["sweep_ticks_unreadable"]
        "no_cycle_recorded" when uptime_s > @stale_after_s -> ["sweep_ticks_no_cycle_recorded"]
        _ -> []
      end

    state ++ Enum.map(health[:alerts] || [], &"sweep_tick_#{get(&1, :kind)}: #{get(&1, :id)}")
  end

  defp detail(result) do
    result
    |> Map.drop([:examined, :error])
    |> Enum.flat_map(fn
      {k, v} when is_integer(v) or is_boolean(v) -> [{k, v}]
      {k, v} when is_list(v) -> [{k, length(v)}]
      {k, v} when is_atom(v) and not is_nil(v) -> [{k, to_string(v)}]
      {k, v} when is_binary(v) and byte_size(v) <= 64 -> [{k, v}]
      _ -> []
    end)
    |> Map.new()
  end

  defp int(n) when is_integer(n), do: n
  defp int(_), do: nil

  defp to_string_safe(v) when is_binary(v), do: v
  defp to_string_safe(v), do: inspect(v)

  defp clip(s) do
    if String.length(s) <= 500,
      do: s,
      else: String.slice(s, 0, 500) <> "…[cut at 500 of #{String.length(s)} chars]"
  end

  defp get(map, key, default \\ nil) when is_map(map),
    do: Map.get(map, key, Map.get(map, Atom.to_string(key), default))
end
