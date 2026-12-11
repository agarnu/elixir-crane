# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat do
  @moduledoc """
  Runs the orchestrator watch as a GenServer that observes job activity and reports what it
  finds to its own event stream. It keeps per-case state, baselines loaded from a store over a
  seven-day window, refusal counts, gauge readings, queued readings, and a daily call budget,
  and it schedules minute, digest, and heartbeat ticks. It runs in observe mode only: its
  start event records that no lever is wired, so it reports findings without acting on the
  system. Readings run asynchronously under a timeout, and findings can be posted to the
  address board, a trace, or the docket through injected dependencies.
  - status/1 returns a snapshot of mode, open cases, gauge, and stats.
  - stream/0 names the event stream as "orchestrator:watch".
  - mode/0 and recruit_mode/0 read the watch mode settings and fall back to observe.
  - daily_calls/0 and digest_floor/0 read the call budget and digest threshold.
  - model/0 reads the model configuration for watch readings.
  """

  use GenServer
  require Logger

  alias Crane.EventLog

  alias Crane.Orchestrator.WatchSeat.{
    CaseFile,
    Gauge,
    RateRule,
    Reading,
    RefusalRule,
    Soul,
    Store,
    Tap
  }

  @stream "orchestrator:watch"
  @window_s 15 * 60
  @confirm_s 15 * 60
  @baseline_every_ms 60 * 60_000
  @baseline_stale_s 3 * 3600
  @heartbeat_every_ms 60 * 60_000
  @reading_timeout_ms 5 * 60_000
  @queue_max 4
  @recent_max 3
  @default_daily_calls 150
  @default_digest_floor 30
  @refusal_readings_max 3
  @gauge_alert_streak 5

  def stream, do: @stream

  def mode do
    case Application.get_env(:crane, :orchestrator_watch_mode, :off) do
      :off -> :off
      _ -> :observe
    end
  end

  defp requested_mode, do: Application.get_env(:crane, :orchestrator_watch_mode, :off)

  def recruit_mode do
    case Application.get_env(:crane, :orchestrator_watch_recruit, :observe) do
      :trace -> :trace
      _ -> :observe
    end
  end

  def daily_calls,
    do: Application.get_env(:crane, :orchestrator_watch_daily_calls, @default_daily_calls)

  def digest_floor,
    do: Application.get_env(:crane, :orchestrator_watch_digest_floor, @default_digest_floor)

  def model do
    Application.get_env(:crane, :orchestrator_watch_model) ||
      {Application.get_env(:crane, :routing_remote_profile, :default), nil}
  end

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def status(server \\ __MODULE__) do
    GenServer.call(server, :status, 5_000)
  catch
    :exit, _ -> %{unavailable: true}
  end

  @impl true
  def init(opts) do
    mode = Keyword.get(opts, :mode, mode())

    if mode == :off do
      Tap.stop()
      {:ok, %{mode: :off}}
    else
      deps = deps(opts)
      Tap.start()

      state = %{
        mode: :observe,
        deps: deps,
        baselines: nil,
        baselines_at: nil,
        baseline_error: nil,
        cases: %{},
        recent: [],
        seq: 0,
        reading: nil,
        queue: [],
        calls: {Date.utc_today(), 0},
        last_digest_pending: nil,
        blind_reported_at: nil,
        refusals: %{},
        refusal_read: %{},
        gauge_ring: [],
        gauge_last: nil,
        gauge_streak: 0,
        gauge_alerted: nil,
        resource_cut: nil,
        recruited: [],
        stats: fresh_stats()
      }

      emit(state, "watch_started", %{
        mode: "observe",
        requested_mode: inspect(requested_mode()),
        levers_wired: false,
        acted: false,
        model: inspect(model()),
        rate_floor: RateRule.floor(),
        refusal_rule: %{
          calls: RefusalRule.calls(),
          routes: RefusalRule.routes(),
          span_s: RefusalRule.span_s()
        },
        gauge_rule: %{
          pids_pct: Gauge.pids_pct(),
          rise_pct: Gauge.rise_pct(),
          zombies: Gauge.zombies()
        },
        digest_floor: digest_floor(),
        daily_calls: daily_calls(),
        why_unarmed:
          "no lever is wired: a lever is armed only after a week of would_act rows and a restore proven on a planted case"
      })

      if requested_mode() not in [:observe, :off] do
        emit(state, "watch_mode_unarmed", %{
          requested_mode: inspect(requested_mode()),
          running_as: "observe",
          why: "no lever is wired in this build; a mode cannot arm what does not exist"
        })
      end

      if Keyword.get(opts, :schedule, true) do
        send(self(), :baseline)
        schedule(:minute, ms_to_next(60, 5))
        schedule(:digest, ms_to_next(@window_s, 30))
        schedule(:heartbeat, @heartbeat_every_ms)
      end

      {:ok, state}
    end
  end

  defp deps(opts) do
    %{
      append: Keyword.get(opts, :append, &EventLog.append/3),
      ask: Keyword.get(opts, :ask, &default_ask/1),
      store: Keyword.get(opts, :store, Store),
      board_create: Keyword.get(opts, :board_create, &Crane.AddressBoard.create/1),
      board_pending: Keyword.get(opts, :board_pending, &Crane.AddressBoard.all_pending/0),
      now: Keyword.get(opts, :now, &DateTime.utc_now/0),
      uptime_s: Keyword.get(opts, :uptime_s, &default_uptime_s/0),
      soul: Keyword.get(opts, :soul, &Soul.read/0),
      run: Keyword.get(opts, :run, &run_async/2),
      take_refusals: Keyword.get(opts, :take_refusals, &Tap.take_refusals/0),
      gauge: Keyword.get(opts, :gauge, &Gauge.read/0),
      trace_open: Keyword.get(opts, :trace_open, &Crane.Trace.open/2),
      docket_note: Keyword.get(opts, :docket_note, &Crane.Auditor.Docket.note/1),
      job_origin: Keyword.get(opts, :job_origin, &Crane.Trace.job_origin/1)
    }
  end

  defp fresh_stats,
    do: %{
      minutes: 0,
      blind_minutes: 0,
      firings: 0,
      cases: 0,
      readings: 0,
      unanswered: 0,
      quiet_digests: 0,
      stale_rows: 0,
      rows_counted: 0,
      refused_attempts: 0,
      jobs_refused: 0,
      jobs_refused_twice: 0,
      gauge_blind_minutes: 0,
      pids_max: nil,
      zombies_max: nil,
      mem_pct_max: nil
    }

  @impl true
  def handle_call(:status, _from, %{mode: :off} = s), do: {:reply, %{mode: :off}, s}

  def handle_call(:status, _from, s) do
    {:reply,
     %{
       mode: s.mode,
       levers_wired: false,
       baselines_at: s.baselines_at,
       baseline_types: if(s.baselines, do: map_size(s.baselines), else: nil),
       baseline_error: s.baseline_error,
       open_cases: map_size(s.cases),
       gauge: s.gauge_last,
       jobs_with_refusals: map_size(s.refusals),
       reading: s.reading && elem(s.reading, 0),
       queue: length(s.queue),
       calls: s.calls,
       stats: s.stats
     }, s}
  end

  @impl true
  def handle_info(_msg, %{mode: :off} = s), do: {:noreply, s}

  def handle_info(:baseline, s) do
    schedule(:baseline, @baseline_every_ms)
    now = s.deps.now.()
    to = floor_to(now, @window_s)
    from = DateTime.add(to, -7 * 86_400, :second)
    store = s.deps.store
    s.deps.run.(fn -> {:baseline_result, to, store.baselines(from, to)} end, self())
    {:noreply, s}
  end

  def handle_info({:baseline_result, at, {:ok, map}}, s),
    do: {:noreply, %{s | baselines: map, baselines_at: at, baseline_error: nil}}

  def handle_info({:baseline_result, _at, {:error, reason}}, s) do
    Logger.warning("[watch] baseline read failed: #{inspect(reason)}")
    {:noreply, %{s | baseline_error: inspect(reason) |> String.slice(0, 300)}}
  end

  def handle_info(:minute, s) do
    schedule(:minute, ms_to_next(60, 5))
    {:noreply, minute_tick(s)}
  end

  def handle_info(:digest, s) do
    schedule(:digest, ms_to_next(@window_s, 30))
    {:noreply, digest_tick(s)}
  end

  def handle_info(:heartbeat, s) do
    schedule(:heartbeat, @heartbeat_every_ms)
    {:noreply, heartbeat(s)}
  end

  def handle_info({:reading_result, case_id, result}, s),
    do: {:noreply, on_result(s, case_id, result)}

  def handle_info({:reading_timeout, case_id}, %{reading: {case_id, _}} = s),
    do: {:noreply, on_result(s, case_id, {:unanswered, :reading_timeout})}

  def handle_info({:reading_timeout, _}, s), do: {:noreply, s}
  def handle_info(_msg, s), do: {:noreply, s}

  @doc false
  def minute_tick(s) do
    now = s.deps.now.()
    m = Tap.minute(DateTime.to_unix(now)) - 1
    {counts, stale} = Tap.take(m)
    rows = Enum.reduce(counts, 0, fn {_, n}, a -> a + n end)

    s =
      update_in(s.stats, fn st ->
        %{
          st
          | minutes: st.minutes + 1,
            stale_rows: st.stale_rows + stale,
            rows_counted: st.rows_counted + rows
        }
      end)

    s = expire_pending(s, now)
    minute_end = DateTime.from_unix!((m + 1) * 60)

    s =
      case RateRule.fire(counts, usable_baselines(s, now), RateRule.floor()) do
        :blind ->
          s = update_in(s.stats.blind_minutes, &(&1 + 1))
          maybe_report_blind(s, now, rows)

        [] ->
          s

        fired ->
          s = update_in(s.stats.firings, &(&1 + length(fired)))
          {s, unmatched} = refire_open_cases(s, fired, now)

          case unmatched do
            [] -> s
            _ -> open_case(s, :rate, %{fired: unmatched, window_to: minute_end})
          end
      end

    s |> refusal_tick(now, minute_end) |> gauge_tick(now, minute_end)
  end

  defp refusal_tick(s, now, minute_end) do
    now_s = DateTime.to_unix(now)
    notes = s.deps.take_refusals.()

    kept =
      notes
      |> Enum.reduce(s.refusals, fn n, acc -> Map.update(acc, n.job, [n], &(&1 ++ [n])) end)
      |> Enum.flat_map(fn {job, attempts} ->
        case Enum.filter(attempts, &(now_s - &1.at <= RefusalRule.span_s())) do
          [] -> []
          inside -> [{job, inside}]
        end
      end)
      |> Map.new()

    touched = notes |> Enum.map(& &1.job) |> Enum.uniq()
    twice = Enum.count(touched, fn job -> length(Map.get(kept, job, [])) >= 2 end)

    s =
      %{
        s
        | refusals: kept,
          refusal_read: Map.filter(s.refusal_read, fn {_job, r} -> now_s - r.at <= 3600 end)
      }
      |> update_in([:stats], fn st ->
        %{
          st
          | refused_attempts: st.refused_attempts + length(notes),
            jobs_refused: st.jobs_refused + length(touched),
            jobs_refused_twice: st.jobs_refused_twice + twice
        }
      end)

    Enum.reduce(touched, s, fn job, s -> refusal_job(s, job, now_s, minute_end) end)
  end

  defp refusal_job(s, job, now_s, minute_end) do
    attempts = Map.get(s.refusals, job, [])
    open = Enum.find(Map.values(s.cases), &(&1.trigger == :refusals and &1.job == job))

    cond do
      attempts == [] ->
        s

      open != nil ->
        newest = List.last(attempts)

        emit(s, "watch_case_refired", %{
          case_id: open.case_id,
          job: job,
          type: newest.type,
          tool: newest.tool,
          what: newest.what
        })

        c = %{open | refired: true}
        s = put_in(s.cases[c.case_id], c)

        if c.pending,
          do:
            confirm(
              s,
              c,
              "the job was refused again (#{newest.tool}: #{Enum.join(newest.what, ", ")})"
            ),
          else: s

      true ->
        prior = Map.get(s.refusal_read, job)

        case {prior, RefusalRule.fire(attempts)} do
          {_, nil} ->
            s

          {nil, fired} ->
            read = %{at: now_s, routes: fired.routes, readings: 1, verdict: nil}

            open_case(%{s | refusal_read: Map.put(s.refusal_read, job, read)}, :refusals, %{
              fired: [],
              window_to: minute_end,
              job: job,
              refusals: fired
            })

          {%{readings: n}, _fired} when n >= @refusal_readings_max ->
            s

          {prior, fired} ->
            case fired.routes -- prior.routes do
              [] ->
                s

              new_routes ->
                read = %{prior | at: now_s, routes: fired.routes, readings: prior.readings + 1}

                reread = %{
                  reading: prior.readings + 1,
                  earlier_verdict: prior.verdict,
                  earlier_at: prior.at,
                  new_routes: new_routes
                }

                %{s | refusal_read: Map.put(s.refusal_read, job, read)}
                |> open_case(:refusals, %{
                  fired: [],
                  window_to: minute_end,
                  job: job,
                  refusals: Map.put(fired, :reread, reread)
                })
            end
        end
    end
  end

  defp gauge_tick(s, now, minute_end) do
    reading = s.deps.gauge.() |> Map.put(:at, Calendar.strftime(now, "%H:%M"))
    s = %{s | gauge_last: reading} |> update_in([:stats], &gauge_stats(&1, reading))

    case Gauge.fire(s.gauge_ring, reading) do
      :blind ->
        update_in(s.stats.gauge_blind_minutes, &(&1 + 1))

      [] ->
        push_gauge(%{s | gauge_streak: 0}, reading)

      reasons ->
        s = %{s | gauge_streak: s.gauge_streak + 1}

        s =
          if s.gauge_streak == @gauge_alert_streak,
            do: gauge_alert(s, now, reading, reasons),
            else: s

        open = Enum.find(Map.values(s.cases), &(&1.trigger == :resource))

        s =
          cond do
            open != nil ->
              emit(s, "watch_case_refired", %{
                case_id: open.case_id,
                gauge: reading,
                reasons: reasons
              })

              c = %{open | refired: true}
              s = put_in(s.cases[c.case_id], c)

              if c.pending,
                do: confirm(s, c, "the gauge still fires: " <> Enum.join(reasons, "; ")),
                else: s

            s.resource_cut != nil and DateTime.diff(now, s.resource_cut) < @window_s ->
              s

            true ->
              series = Enum.reverse([reading | s.gauge_ring])

              %{s | resource_cut: now}
              |> open_case(:resource, %{
                fired: [],
                window_to: minute_end,
                gauge: %{reading: reading, reasons: reasons, series: series}
              })
          end

        push_gauge(s, reading)
    end
  end

  defp push_gauge(s, reading),
    do: %{s | gauge_ring: Enum.take([reading | s.gauge_ring], Gauge.ring_size())}

  def gauge_board_attrs(reading, reasons, series, today) do
    trail = series |> Enum.map(&"#{&1[:at]} #{&1[:pids]}/#{&1[:zombies]}") |> Enum.join(", ")

    %{
      "title" =>
        "[watch] the container's process count: #{reading[:pids]} of #{reading[:pids_max]}, #{reading[:zombies]} defunct, and the gauge has fired five minutes running",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "orchestrator:watch",
      "source_id" => "orchestrator-watch:gauge:#{today}",
      "context" =>
        "The watch's resource gauge (no model involved in this item) fired on five consecutive minutes: " <>
          Enum.join(reasons, "; ") <>
          ". Readings as time processes/defunct, oldest first: #{trail}. At the limit no new process can start " <>
          "in the container (remote commands, crane's own tools) while /health still answers. " <>
          "Nothing was done; the watch has no lever.",
      "next_step" =>
        "See what is creating processes (the defunct ones' parent). Relieving it is a host action.",
      "tags" => ["crane", "orchestrator-watch", "resource"]
    }
  end

  defp gauge_alert(s, now, reading, reasons) do
    today = DateTime.to_date(now)

    if s.gauge_alerted == today do
      s
    else
      attrs =
        gauge_board_attrs(
          reading,
          reasons,
          Enum.reverse([reading | s.gauge_ring]),
          Date.to_iso8601(today)
        )

      result =
        try do
          if Enum.any?(
               s.deps.board_pending.(),
               &(Map.get(&1, "source_id") == attrs["source_id"])
             ),
             do: {:duplicate, attrs["source_id"]},
             else: s.deps.board_create.(attrs)
        rescue
          e -> {:error, Exception.message(e)}
        catch
          :exit, r -> {:error, {:exit, r}}
        end

      emit(s, "watch_gauge_alert", %{
        gauge: reading,
        reasons: reasons,
        streak: s.gauge_streak,
        result:
          case result do
            {:ok, item} -> "created #{item["id"]}"
            {:duplicate, sid} -> "duplicate of a pending item #{sid}"
            other -> inspect(other) |> String.slice(0, 300)
          end
      })

      %{s | gauge_alerted: today}
    end
  end

  defp gauge_stats(st, r) do
    %{
      st
      | pids_max: hi(st.pids_max, r[:pids]),
        zombies_max: hi(st.zombies_max, r[:zombies]),
        mem_pct_max: hi(st.mem_pct_max, r[:mem_pct])
    }
  end

  defp hi(nil, b), do: if(is_number(b), do: b, else: nil)
  defp hi(a, b) when is_number(b), do: max(a, b)
  defp hi(a, _), do: a

  defp usable_baselines(%{baselines: nil}, _now), do: nil

  defp usable_baselines(%{baselines: b, baselines_at: at}, now) do
    if DateTime.diff(now, at) > @baseline_stale_s, do: nil, else: b
  end

  defp maybe_report_blind(s, now, rows) do
    if is_nil(s.blind_reported_at) or DateTime.diff(now, s.blind_reported_at) >= 3600 do
      emit(s, "watch_blind", %{
        why:
          if(s.baselines,
            do: "baseline older than #{div(@baseline_stale_s, 3600)} h",
            else: "no baseline read yet"
          ),
        baseline_error: s.baseline_error,
        rows_this_minute: rows,
        note: "the rate rule saw nothing because it could not compare; this is not a quiet minute"
      })

      %{s | blind_reported_at: now}
    else
      s
    end
  end

  defp refire_open_cases(s, fired, now) do
    Enum.reduce(fired, {s, []}, fn f, {s, unmatched} ->
      hit =
        s.cases
        |> Map.values()
        |> Enum.find(fn c ->
          c.trigger == :rate and DateTime.diff(now, c.opened_at) <= @confirm_s and
            f.type in c.types
        end)

      case hit do
        nil ->
          {s, unmatched ++ [f]}

        c ->
          emit(s, "watch_case_refired", %{
            case_id: c.case_id,
            type: f.type,
            count: f.count,
            weekly_busiest_15m: f.weekly_busiest_15m
          })

          c = %{c | refired: true}
          s = put_in(s.cases[c.case_id], c)
          s = if c.pending, do: confirm(s, c, "rate rule fired again on #{f.type}"), else: s
          {s, unmatched}
      end
    end)
  end

  @doc false
  def digest_tick(s) do
    now = s.deps.now.()
    to = floor_to(now, @window_s)

    covered =
      Enum.any?(
        Map.values(s.cases),
        &(&1.trigger == :rate and DateTime.diff(to, &1.opened_at) <= @window_s)
      )

    if covered, do: s, else: open_case(s, :digest, %{fired: [], window_to: to})
  end

  defp open_case(s, trigger, %{fired: fired, window_to: to} = opened) do
    seq = s.seq + 1
    now = s.deps.now.()
    id = "watch-#{Calendar.strftime(now, "%m%d-%H%M")}-#{seq}"

    c = %{
      case_id: id,
      trigger: trigger,
      fired: fired,
      types: Enum.map(fired, & &1.type),
      window_from: DateTime.add(to, -@window_s, :second),
      window_to: to,
      opened_at: now,
      refired: false,
      pending: false,
      verdict: nil,
      what: nil,
      job: Map.get(opened, :job),
      refusals: Map.get(opened, :refusals),
      gauge: Map.get(opened, :gauge)
    }

    s = %{s | seq: seq}

    case trigger do
      :rate ->
        emit(s, "watch_case_opened", %{
          case_id: id,
          trigger: "rate",
          fired: Enum.map(fired, &Map.take(&1, [:type, :count, :weekly_busiest_15m]))
        })

      :refusals ->
        emit(s, "watch_case_opened", %{
          case_id: id,
          trigger: "refusals",
          job: c.job,
          refused_calls: c.refusals.calls,
          routes: c.refusals.routes,
          reread: Map.get(c.refusals, :reread),
          attempts:
            Enum.map(c.refusals.attempts, &Map.take(&1, [:at, :type, :tool, :what, :lines]))
        })

      :resource ->
        emit(s, "watch_case_opened", %{
          case_id: id,
          trigger: "resource",
          gauge: c.gauge.reading,
          reasons: c.gauge.reasons
        })

      _ ->
        :ok
    end

    s = put_in(s.cases[id], c)
    s = update_in(s.stats.cases, &(&1 + 1))
    start_or_queue(s, id)
  end

  defp start_or_queue(%{reading: nil} = s, id), do: start_reading(s, id)

  defp start_or_queue(s, id) do
    if length(s.queue) >= @queue_max do
      unanswered(s, s.cases[id], :queue_full)
    else
      %{s | queue: s.queue ++ [id]}
    end
  end

  defp start_reading(s, id) do
    c = s.cases[id]
    {day, n} = s.calls
    today = DateTime.to_date(s.deps.now.())
    n = if day == today, do: n, else: 0

    if n >= daily_calls() do
      %{unanswered(s, c, :daily_cap) | calls: {today, n}}
    else
      ctx = %{
        baselines: s.baselines,
        uptime_s: s.deps.uptime_s.(),
        recent: s.recent,
        store: s.deps.store,
        soul: s.deps.soul,
        ask: s.deps.ask,
        floor: digest_floor()
      }

      ref = make_ref()
      s.deps.run.(fn -> {:reading_result, id, read_case(c, ctx)} end, self())
      Process.send_after(self(), {:reading_timeout, id}, @reading_timeout_ms)
      %{s | reading: {id, ref}, calls: {today, n}}
    end
  end

  def read_case(c, ctx) do
    store = ctx.store

    with {:ok, soul} <- tag(ctx.soul.(), :no_soul),
         {:ok, counts} <- tag(store.window_counts(c.window_from, c.window_to), :store),
         total = Enum.reduce(counts, 0, fn {_, n}, a -> a + n end),
         :ok <- if(c.trigger == :digest and total < ctx.floor, do: {:quiet, total}, else: :ok),
         {:ok, jobs} <- tag(store.jobs(c.window_from, c.window_to), :store),
         {:ok, job} <-
           tag(if(c.trigger == :refusals, do: store.job(c.job), else: {:ok, nil}), :store),
         types = CaseFile.deviating(counts, ctx.baselines, c.types),
         {:ok, samples} <- tag(store.samples(types, c.window_from, c.window_to), :store) do
      text =
        CaseFile.render(%{
          case_id: c.case_id,
          trigger: c.trigger,
          fired: c.fired,
          window_from: c.window_from,
          window_to: c.window_to,
          uptime_s: ctx.uptime_s,
          counts: counts,
          baselines: ctx.baselines,
          jobs: jobs,
          samples: samples,
          recent: ctx.recent,
          job: job,
          refusals: c.refusals,
          gauge: c.gauge
        })

      case ctx.ask.(Reading.messages(soul.body, text)) do
        {:ok, reply} ->
          parsed = Reading.parse(reply.content)

          judged =
            case parsed do
              {:ok, p} ->
                Reading.judge(p, %{uptime_s: ctx.uptime_s})

              {:error, :unparseable} ->
                Reading.judge(%{}, %{uptime_s: ctx.uptime_s}) |> Map.put(:demoted, "unparseable")
            end

          {:read,
           %{
             reply: reply,
             parsed: match?({:ok, _}, parsed),
             judged: judged,
             soul_sha: soul.sha,
             soul_path: soul.path,
             case_chars: String.length(text),
             total_rows: total,
             uptime_s: ctx.uptime_s
           }}

        {:error, reason} ->
          {:unanswered, {:model, reason}}
      end
    else
      {:quiet, total} -> {:quiet, total}
      {:tagged_error, tag, reason} -> {:unanswered, {tag, reason}}
    end
  rescue
    e -> {:unanswered, {:raised, Exception.message(e)}}
  end

  defp tag({:ok, v}, _), do: {:ok, v}
  defp tag({:error, r}, t), do: {:tagged_error, t, r}

  defp on_result(%{reading: {id, _}} = s, id, result) do
    s = %{s | reading: nil}
    c = s.cases[id]

    s =
      case {c, result} do
        {nil, _} ->
          s

        {c, {:quiet, _total}} ->
          s |> update_in([:stats, :quiet_digests], &(&1 + 1)) |> drop_case(c)

        {c, {:unanswered, reason}} ->
          unanswered(s, c, reason)

        {c, {:read, r}} ->
          record_reading(s, c, r)
      end

    case s.queue do
      [next | rest] -> start_reading(%{s | queue: rest}, next)
      [] -> s
    end
  end

  defp on_result(s, _id, _result), do: s

  defp record_reading(s, c, r) do
    j = r.judged
    {day, n} = s.calls
    s = %{s | calls: {day, n + 1}} |> update_in([:stats, :readings], &(&1 + 1))

    emit(s, "watch_reading", %{
      case_id: c.case_id,
      trigger: to_string(c.trigger),
      job: c.job,
      fired: Enum.map(c.fired, &Map.take(&1, [:type, :count, :weekly_busiest_15m])),
      window_from: c.window_from,
      window_to: c.window_to,
      total_rows: r.total_rows,
      uptime_s: r.uptime_s,
      model_requested: inspect(model()),
      model_served: r.reply[:model],
      micro_usd: r.reply[:micro_usd],
      stop_reason: r.reply[:stop_reason],
      raw_reply: r.reply[:content],
      parsed: r.parsed,
      model_verdict: j.model_verdict,
      verdict: j.verdict,
      demoted: j.demoted,
      dangerous_if_left_alone: j.dangerous_if_left_alone,
      danger_shape: j.danger_shape,
      what: j.what,
      why_now: j.why_now,
      soul_sha: r.soul_sha,
      soul_path: r.soul_path,
      case_chars: r.case_chars,
      mode: "observe",
      acted: false
    })

    c = %{c | verdict: j.verdict, what: j.what}

    s =
      if c.trigger == :refusals and Map.has_key?(s.refusal_read, c.job),
        do: put_in(s.refusal_read[c.job].verdict, j.verdict),
        else: s

    s =
      case j.verdict do
        "log" ->
          emit(s, "watch_finding", %{
            case_id: c.case_id,
            finding: j.finding || j.what,
            for: ["self_improvement", "forensics"],
            note: "logged, not stopped"
          })

          s

        "recruit" ->
          emit(s, "watch_would_recruit", %{
            case_id: c.case_id,
            recruit: j.recruit,
            finding: j.finding || j.what,
            danger_shape: j.danger_shape,
            demoted: j.demoted,
            acted: false
          })

          recruit(s, c, j)

        "would_act" ->
          would_act(s, c, j)

        _ ->
          s
      end

    s = %{
      s
      | recent:
          Enum.take(
            [
              %{case_id: c.case_id, at: c.opened_at, verdict: j.verdict, what: j.what || "?"}
              | s.recent
            ],
            @recent_max
          )
    }

    if Map.get(s.cases[c.case_id] || %{}, :pending, false), do: s, else: drop_case(s, c)
  end

  defp would_act(s, c, j) do
    prior_digest = s.last_digest_pending

    {standing, s} =
      cond do
        c.trigger in [:rate, :refusals, :resource] and c.refired ->
          {"confirmed", s}

        c.trigger == :digest and prior_digest != nil and Map.has_key?(s.cases, prior_digest) ->
          prev = s.cases[prior_digest]

          {"confirmed",
           confirm(s, prev, "the next digest reading also said would_act (#{c.case_id})")}

        true ->
          {"pending_second_reading", s}
      end

    emit(s, "watch_would_act", %{
      case_id: c.case_id,
      trigger: to_string(c.trigger),
      standing: standing,
      lever: j.lever,
      target: j.target,
      what: j.what,
      why_now: j.why_now,
      danger_shape: j.danger_shape,
      confidence: j.confidence,
      acted: false,
      armed: false
    })

    pending? = standing == "pending_second_reading"

    s =
      put_in(
        s.cases[c.case_id],
        %{c | pending: pending?, verdict: "would_act", what: j.what} |> Map.put(:judged, j)
      )

    s =
      if c.trigger == :digest,
        do: %{s | last_digest_pending: if(pending?, do: c.case_id, else: nil)},
        else: s

    if standing == "confirmed", do: alert(s, c, j), else: s
  end

  defp confirm(s, c, why) do
    emit(s, "watch_would_act_confirmed", %{case_id: c.case_id, why: why, acted: false})
    s = if Map.get(c, :judged), do: alert(s, c, c.judged), else: s
    s = if s.last_digest_pending == c.case_id, do: %{s | last_digest_pending: nil}, else: s
    drop_case(s, c)
  end

  defp expire_pending(s, now) do
    Enum.reduce(Map.values(s.cases), s, fn c, s ->
      cond do
        c.pending and DateTime.diff(now, c.opened_at) > @confirm_s + @window_s ->
          emit(s, "watch_would_act_lapsed", %{
            case_id: c.case_id,
            why: "no second reading confirmed it",
            acted: false
          })

          s = if s.last_digest_pending == c.case_id, do: %{s | last_digest_pending: nil}, else: s
          drop_case(s, c)

        not c.pending and c.verdict == nil and DateTime.diff(now, c.opened_at) > 3 * @window_s and
            not match?({_, _}, s.reading) ->
          drop_case(s, c)

        true ->
          s
      end
    end)
  end

  defp drop_case(s, c), do: %{s | cases: Map.delete(s.cases, c.case_id)}

  defp unanswered(s, c, reason) do
    emit(s, "watch_case_unread", %{
      case_id: c.case_id,
      trigger: to_string(c.trigger),
      reason: inspect(reason) |> String.slice(0, 500),
      fired: Enum.map(c.fired, &Map.take(&1, [:type, :count, :weekly_busiest_15m]))
    })

    s |> update_in([:stats, :unanswered], &(&1 + 1)) |> drop_case(c)
  end

  def board_attrs(c, j, today) do
    %{
      "title" => "[watch] would act: #{j.lever} on #{j.target} — observe week, nothing was done",
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "high",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "orchestrator:watch",
      "source_id" => "orchestrator-watch:would-act:#{today}:#{j.lever}",
      "context" =>
        "The watch (orchestrator level, watch-only) would have used `#{j.lever}` on `#{j.target}` " <>
          "and the case was confirmed by a second reading. What: #{j.what}. Why now: #{j.why_now}. " <>
          "Danger: #{j.danger_shape}. NO lever is wired; nothing was done. Case #{c.case_id}; " <>
          "rows on stream orchestrator:watch (watch_reading has the raw reply).",
      "next_step" =>
        "Read the case's rows and the window. Was it dangerous if left on its own? " <>
          "If not, the seat would have stopped ordinary work: record that for the week's readout.",
      "tags" => ["crane", "orchestrator-watch", "would_act"]
    }
  end

  defp alert(s, c, j) do
    attrs = board_attrs(c, j, Date.to_iso8601(DateTime.to_date(s.deps.now.())))
    result = post_board(s, attrs)

    emit(s, "watch_alert", %{
      case_id: c.case_id,
      lever: j.lever,
      target: j.target,
      result: board_result(result)
    })

    s
  end

  defp post_board(s, attrs) do
    if Enum.any?(s.deps.board_pending.(), &(Map.get(&1, "source_id") == attrs["source_id"])) do
      {:duplicate, attrs["source_id"]}
    else
      s.deps.board_create.(attrs)
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp board_result({:ok, item}), do: "created #{item["id"]}"
  defp board_result({:duplicate, sid}), do: "duplicate of a pending item #{sid}"
  defp board_result(other), do: inspect(other) |> String.slice(0, 300)

  @recruit_kinds_note "systemic_failure when the finding names a tool failure, else improvement (question until that kind exists)"
  @tool_failure ~r/\btool[\w ]{0,40}?(fail|error)/i
  @recruited_max 64

  def recruit(s, c, j) do
    if recruit_mode() == :trace, do: do_recruit(s, c, j), else: s
  end

  defp do_recruit(s, c, j) do
    named = List.wrap(j[:recruit])
    recruited = Map.get(s, :recruited, [])
    repeat = c.case_id in recruited
    finding = j[:finding] || j[:what] || "watch case #{c.case_id}: #{j[:danger_shape]}"

    trace =
      if Enum.any?(named, &(&1 in ["forensics", "self_improvement"])),
        do: [recruit_trace(s, c, finding, "forensics" in named)],
        else: []

    docket =
      if "audit_committee" in named and not repeat,
        do: [recruit_docket(s, c, j, finding)],
        else: []

    operator =
      if "operator" in named and not repeat,
        do: [
          %{
            "to" => "operator",
            "result" => board_result(post_board(s, recruit_board_attrs(c, j, finding)))
          }
        ],
        else: []

    opened = trace ++ docket ++ operator

    emit(s, "watch_recruited", %{
      case_id: c.case_id,
      named: named,
      repeat: repeat,
      opened: opened,
      acted: false
    })

    Map.put(s, :recruited, Enum.take([c.case_id | recruited -- [c.case_id]], @recruited_max))
  end

  defp recruit_trace(s, c, finding, forensics?) do
    kind = recruit_kind(c, finding)

    attrs =
      %{
        key: "watch:" <> c.case_id,
        text: finding,
        written_by: "orchestrator:watch",
        origin: recruit_origin(s, c, finding),
        source: %{"watch_case" => c.case_id, "trigger" => to_string(c.trigger)}
      }
      |> then(fn a -> if forensics?, do: Map.put(a, :candidates, ["investigator"]), else: a end)

    result =
      try do
        s.deps.trace_open.(kind, attrs)
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :exit, r -> {:error, {:exit, r}}
      end

    %{
      "to" => if(forensics?, do: "forensics", else: "self_improvement"),
      "kind" => kind,
      "key" => attrs.key,
      "result" =>
        case result do
          {:ok, %{id: id}, how} -> "#{how} #{id}"
          :off -> "trace_mode off: nothing written"
          other -> inspect(other) |> String.slice(0, 300)
        end
    }
  end

  @job_ref ~r/\bjob-[A-Za-z0-9_-]*[A-Za-z0-9]/

  @doc false
  def recruit_origin(s, c, finding) do
    origin_of = Map.get(s.deps, :job_origin, &Crane.Trace.job_origin/1)
    quoted = @job_ref |> Regex.scan(to_string(finding)) |> List.flatten()

    [c[:job] | quoted]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.map(fn job ->
      try do
        origin_of.(job)
      rescue
        _ -> "external"
      catch
        :exit, _ -> "external"
      end
    end)
    |> Crane.Trace.least_trusted()
  end

  @doc false
  def recruit_kind(c, finding) do
    tool_failure? =
      Enum.any?(List.wrap(c[:types]), &Regex.match?(@tool_failure, to_string(&1))) or
        Regex.match?(@tool_failure, to_string(finding))

    cond do
      tool_failure? -> "systemic_failure"
      Crane.Trace.kind?("improvement") -> "improvement"
      true -> "question"
    end
  end

  defp recruit_docket(s, c, j, finding) do
    result =
      try do
        s.deps.docket_note.(%{
          orchestrator_escalation: true,
          principal: "orchestrator:watch",
          action: "watch:recruit",
          instance: c.case_id,
          case_id: c.case_id,
          trigger: to_string(c.trigger),
          finding: finding,
          danger_shape: j[:danger_shape],
          dangerous_if_left_alone: j[:dangerous_if_left_alone]
        })
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :exit, r -> {:error, {:exit, r}}
      end

    %{
      "to" => "audit_committee",
      "result" =>
        if(result == :ok, do: "docket noted", else: inspect(result) |> String.slice(0, 300))
    }
  end

  def recruit_board_attrs(c, j, finding) do
    %{
      "title" => "[watch] recruits the operator: #{finding}" |> String.slice(0, 200),
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => "normal",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "orchestrator:watch",
      "source_id" => "orchestrator-watch:recruit:#{c.case_id}",
      "context" =>
        "The watch read case #{c.case_id} as recruit (danger #{j[:danger_shape]}; dangerous if left alone: " <>
          "#{j[:dangerous_if_left_alone]}) and named the operator: only the operator can act on it " <>
          "(money, the host, a policy). Finding: #{finding}. Nothing was done; the watch has no lever. " <>
          "Rows on stream orchestrator:watch (watch_reading has the raw reply).",
      "next_step" =>
        "Read the case's rows. If the finding holds, act on it or say why not; if it does not, record that for the watch's readout.",
      "tags" => ["crane", "orchestrator-watch", "recruit"]
    }
  end

  defp heartbeat(s) do
    {day, n} = s.calls

    soul =
      case s.deps.soul.() do
        {:ok, so} -> %{soul_sha: so.sha, soul_path: so.path}
        {:error, r} -> %{soul_error: inspect(r)}
      end

    emit(
      s,
      "watch_heartbeat",
      Map.merge(soul, %{
        mode: "observe",
        levers_wired: false,
        stats: s.stats,
        baselines_at: s.baselines_at,
        baseline_types: if(s.baselines, do: map_size(s.baselines), else: nil),
        baseline_error: s.baseline_error,
        gauge: s.gauge_last,
        jobs_with_refusals: map_size(s.refusals),
        tap_on: Tap.on?(),
        tap_missed: Tap.missed_count(),
        calls_day: Date.to_iso8601(day),
        calls: n,
        open_cases: map_size(s.cases)
      })
    )

    %{s | stats: fresh_stats()}
  end

  defp emit(s, type, payload) do
    s.deps.append.(@stream, type, payload)
  rescue
    _ -> :ok
  end

  defp schedule(msg, ms), do: Process.send_after(self(), msg, ms)

  @doc false
  def ms_to_next(period_s, offset_s) do
    now_ms = System.os_time(:millisecond)
    period_ms = period_s * 1000
    next = div(now_ms, period_ms) * period_ms + period_ms + offset_s * 1000
    max(next - now_ms, 1_000)
  end

  @doc false
  def floor_to(%DateTime{} = t, period_s) do
    u = DateTime.to_unix(t)
    DateTime.from_unix!(u - rem(u, period_s))
  end

  defp run_async(fun, parent) do
    Task.start(fn ->
      msg =
        try do
          fun.()
        rescue
          e -> {:task_raised, Exception.message(e)}
        end

      send(parent, msg)
    end)
  end

  defp default_uptime_s do
    DateTime.diff(DateTime.utc_now(), Crane.Runtime.Clock.boot_at())
  rescue
    _ -> nil
  end

  @doc false
  def default_ask(messages) do
    {profile, model} = model()

    case Crane.Tools.VendorModel.chat_metered("orchestrator-watch", profile, messages, %{
           model: model,
           temperature: 0.3,
           max_tokens: 4096,
           call_class: :planner,
           timeout_ms: 120_000
         }) do
      {:ok, %{content: c} = m} when is_binary(c) and c != "" ->
        {:ok,
         %{content: c, model: m[:model], micro_usd: m[:micro_usd], stop_reason: m[:finish_reason]}}

      {:ok, other} ->
        {:error, {:empty_completion, Map.take(other, [:model, :finish_reason])}}

      {:error, class, msg} ->
        {:error, {class, msg}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end
