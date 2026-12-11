# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.Session do
  @moduledoc """
  Runs the evolution session as a GenServer that starts at most one self-improvement session
  per UTC day, either on a scheduled slot or when an operator requests it. Before starting, it
  checks the evolution mode, an auditor freeze, whether a session already started today, and a
  cost estimate against the spend envelope, recording each refusal as a skip event. Running
  sessions advance through their phases on step and check timers, and the process keeps the
  in-flight state and the next wake time.
  - run_now/2 requests an immediate attempt and returns an error tuple when it is refused.
  - status/1 reports the mode, slot, next wake time, the in-flight session, and recent session
    events.
  - estimate/1 computes the spend estimate for a session with a given number of items.
  - stream/0 and responses/0 return the event stream name and the allowed response kinds.
  """

  use GenServer
  require Logger

  alias Crane.Evolution
  alias Crane.Evolution.{Report, Survey}

  @stream "evolution:sessions"
  @actor "steward"
  @channel "activation"
  @responses ~w(gradient convene code test_first drop)
  @plan_steps 10
  @est_job_steps 10
  @plan_minutes 30
  @poll_ms 60_000
  @rows_read 2_000
  @never_named ~w(engineer operator telegram_operator orchestrator steward)
  @raw_clip 2_000

  def stream, do: @stream
  def actor_id, do: @actor
  def responses, do: @responses

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def run_now(opts \\ [], server \\ __MODULE__) do
    GenServer.call(server, {:run_now, opts}, 30_000)
  catch
    :exit, _ -> {:error, :session_not_running}
  end

  def status(server \\ __MODULE__) do
    GenServer.call(server, :status, 15_000)
  catch
    :exit, _ ->
      %{running: false, mode: Evolution.mode(), note: "the session server is not running"}
  end

  @impl true
  def init(opts) do
    p = Evolution.params()

    state = %{
      slot: Keyword.get(opts, :slot, p.session_slot_utc),
      max_items: Keyword.get(opts, :max_items, p.session_max_items),
      follow_minutes: Keyword.get(opts, :follow_minutes, p.session_follow_minutes),
      plan_minutes: Keyword.get(opts, :plan_minutes, @plan_minutes),
      poll_ms: Keyword.get(opts, :poll_ms, @poll_ms),
      mode_fn: Keyword.get(opts, :mode_fn, &Evolution.mode/0),
      now_fn: Keyword.get(opts, :now_fn, &DateTime.utc_now/0),
      append: Keyword.get(opts, :append, &Crane.EventLog.append/3),
      fetch: Keyword.get(opts, :fetch, &Crane.EventLog.fetch/2),
      freeze_fn: Keyword.get(opts, :freeze_fn, &default_frozen?/0),
      envelope_fn: Keyword.get(opts, :envelope_fn, &Crane.CostLedger.check_api_envelope/1),
      survey_fn: Keyword.get(opts, :survey_fn, &Survey.snapshot/1),
      enqueue_fn: Keyword.get(opts, :enqueue_fn, &default_enqueue/1),
      job_fn: Keyword.get(opts, :job_fn, &default_job/1),
      kill_fn: Keyword.get(opts, :kill_fn, &default_kill/1),
      boost_fn: Keyword.get(opts, :boost_fn, &default_boost/4),
      open_fn: Keyword.get(opts, :open_fn, &Crane.Trace.open/2),
      trace_fn: Keyword.get(opts, :trace_fn, &default_trace/1),
      actor_fn: Keyword.get(opts, :actor_fn, &default_actor?/1),
      ledger_tick_fn: Keyword.get(opts, :ledger_tick_fn, &default_ledger_tick/0),
      changes_fn: Keyword.get(opts, :changes_fn, &default_changes/0),
      report_fn: Keyword.get(opts, :report_fn, &default_report/2),
      wake_timer: nil,
      next_wake_at: nil,
      check_timer: nil,
      current: nil
    }

    state = state |> recover() |> schedule_wake()

    Logger.info(
      "[evolution_session] started, mode: #{state.mode_fn.()}, next slot: #{DateTime.to_iso8601(state.next_wake_at)}"
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:wake, state) do
    state = %{state | wake_timer: nil}

    state =
      case rows(state) do
        {:ok, rows} ->
          if state.mode_fn.() == :off or scheduled_today?(rows, state.now_fn.()),
            do: state,
            else: attempt(state, %{trigger: "scheduled", by: nil}) |> elem(1)

        {:error, _} ->
          attempt(state, %{trigger: "scheduled", by: nil}) |> elem(1)
      end

    {:noreply, schedule_wake(state)}
  end

  def handle_info(:step, %{current: nil} = state), do: {:noreply, state}
  def handle_info(:step, state), do: {:noreply, step(state)}

  def handle_info(:check, %{current: nil} = state), do: {:noreply, %{state | check_timer: nil}}
  def handle_info(:check, state), do: {:noreply, step(%{state | check_timer: nil})}

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call({:run_now, opts}, _from, state) do
    by = opts |> Keyword.get(:by) |> then(&(&1 && String.slice(to_string(&1), 0, 80)))
    {reply, state} = attempt(state, %{trigger: "operator", by: by})
    {:reply, reply, state}
  end

  def handle_call(:status, _from, state) do
    recent =
      case rows(state) do
        {:ok, rows} ->
          rows
          |> Enum.take(20)
          |> Enum.map(
            &Map.merge(
              Map.take(&1.payload, ["session_id", "trigger", "reason", "phase", "path"]),
              %{"type" => &1.type, "at" => iso(&1.at)}
            )
          )

        {:error, r} ->
          [%{"not_read" => inspect(r) |> String.slice(0, 200)}]
      end

    reply = %{
      mode: state.mode_fn.(),
      slot_utc: format_slot(state.slot),
      next_slot_at: state.next_wake_at && DateTime.to_iso8601(state.next_wake_at),
      max_items: state.max_items,
      follow_minutes: state.follow_minutes,
      in_flight:
        state.current && Map.take(state.current, [:id, :trigger, :phase, :plan_job, :started_at]),
      recent: recent
    }

    {:reply, reply, state}
  end

  def estimate(max_items) do
    calls = @plan_steps + max_items * Evolution.params().workshop_max_jobs * @est_job_steps
    calls * Crane.CostLedger.call_cost_profile().blended_call_micro_usd
  end

  defp attempt(state, req) do
    now = state.now_fn.()
    mode = state.mode_fn.()

    cond do
      mode == :off ->
        {{:error, :evolution_off}, state}

      state.current != nil ->
        skip(
          state,
          req,
          "session_running",
          "session #{state.current.id} is in its #{state.current.phase} phase"
        )

        {{:error, {:session_running, state.current.id}}, state}

      true ->
        case rows(state) do
          {:error, r} ->
            skip(
              state,
              req,
              "rows_not_readable",
              "evolution:sessions could not be read (#{inspect(r) |> String.slice(0, 160)}): whether a session already ran today is unknown"
            )

            {{:error, :rows_not_readable}, state}

          {:ok, rows} ->
            est = estimate(state.max_items)

            cond do
              started_today?(rows, now) ->
                skip(
                  state,
                  req,
                  "already_ran_today",
                  "a session already started on #{Date.to_iso8601(DateTime.to_date(now))} (UTC)"
                )

                {{:error, :already_ran_today}, state}

              state.freeze_fn.() ->
                skip(
                  state,
                  req,
                  "auditor_freeze",
                  "an auditor freeze stands: a frozen system does not change itself"
                )

                {{:error, :auditor_freeze}, state}

              (env = safe_envelope(state, est)) != :ok ->
                skip(
                  state,
                  req,
                  "spend_envelope",
                  "CostLedger refused a #{est} µ$ estimate: #{inspect(env) |> String.slice(0, 200)}"
                )

                {{:error, :spend_envelope}, state}

              true ->
                start(state, req, mode, now, rows)
            end
        end
    end
  end

  defp safe_envelope(state, est) do
    state.envelope_fn.(est)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp skip(state, req, reason, detail) do
    Logger.info("[evolution_session] #{req.trigger} session skipped: #{reason} — #{detail}")

    emit(state, "session_skipped", %{
      "trigger" => req.trigger,
      "by" => req.by,
      "reason" => reason,
      "detail" => String.slice(detail, 0, 500)
    })
  end

  def started_today?(rows, now) do
    today = DateTime.to_date(now)
    Enum.any?(rows, &(&1.type == "session_started" and day_of(&1.at) == today))
  end

  def scheduled_today?(rows, now) do
    today = DateTime.to_date(now)

    Enum.any?(rows, fn e ->
      (e.type == "session_started" or
         (e.type == "session_skipped" and e.payload["trigger"] == "scheduled")) and
        day_of(e.at) == today
    end)
  end

  defp start(state, req, mode, now, rows) do
    id = "ev-" <> Calendar.strftime(now, "%Y%m%d-%H%M")

    emit(state, "session_started", %{
      "session_id" => id,
      "trigger" => req.trigger,
      "by" => req.by,
      "mode" => to_string(mode),
      "max_items" => state.max_items,
      "follow_minutes" => state.follow_minutes
    })

    cur = %{
      id: id,
      trigger: req.trigger,
      by: req.by,
      mode: mode,
      phase: :survey,
      started_at: now,
      previous_jobs: yesterday_jobs(rows, now),
      earlier_stops: unreported_stops(rows),
      snapshot: nil,
      plan_job: nil,
      plan_deadline: nil,
      plan: nil,
      items: [],
      follow_deadline: nil,
      followed: nil,
      readback: nil,
      stopped: nil
    }

    send(self(), :step)
    {{:ok, %{session_id: id}}, %{state | current: cur}}
  end

  defp step(%{current: cur} = state) do
    do_step(state, cur.phase)
  rescue
    e ->
      Crane.FailSoft.record("evolution_session.#{state.current.phase}", e)

      stop(
        state,
        "the #{state.current.phase} phase raised: #{Exception.message(e) |> String.slice(0, 200)}"
      )
  catch
    :exit, r ->
      Crane.FailSoft.record("evolution_session.#{state.current.phase}", {:exit, r})

      stop(
        state,
        "the #{state.current.phase} phase exited: #{inspect(r) |> String.slice(0, 200)}"
      )
  end

  defp do_step(%{current: cur} = state, :survey) do
    snap = state.survey_fn.(session_jobs: cur.previous_jobs)
    digest = Survey.digest(snap)

    emit(state, "session_surveyed", %{
      "session_id" => cur.id,
      "counts" => Survey.counts(snap),
      "digest_chars" => String.length(digest),
      "snapshot" => snap
    })

    cur = %{cur | snapshot: snap}

    cond do
      not Survey.plannable?(snap) ->
        plan = %{
          "parsed" => true,
          "items" => [],
          "note" =>
            "the survey holds no row a plan could act on (no open need, no family over the bar, no build item, or those sections were not read)",
          "plan_job" => nil
        }

        emit(
          state,
          "session_planned",
          Map.merge(plan, %{"session_id" => cur.id, "skipped_plan_job" => true})
        )

        advance(%{state | current: %{cur | plan: plan}}, :readback)

      state.freeze_fn.() ->
        stop(%{state | current: cur}, "an auditor freeze stood before the plan job")

      true ->
        payload = plan_payload(cur.id, digest, state.max_items)

        case state.enqueue_fn.(payload) do
          {:ok, job_id} ->
            emit(state, "session_phase", %{
              "session_id" => cur.id,
              "phase" => "plan",
              "job_id" => job_id
            })

            deadline = DateTime.add(state.now_fn.(), state.plan_minutes * 60, :second)

            schedule_check(%{
              state
              | current: %{cur | phase: :plan, plan_job: job_id, plan_deadline: deadline}
            })

          other ->
            plan = %{
              "parsed" => false,
              "items" => [],
              "reason" =>
                "the plan job was not enqueued: #{inspect(other) |> String.slice(0, 200)}",
              "plan_job" => nil
            }

            emit(state, "session_planned", Map.put(plan, "session_id", cur.id))
            advance(%{state | current: %{cur | plan: plan}}, :readback)
        end
    end
  end

  defp do_step(%{current: cur} = state, :plan) do
    now = state.now_fn.()

    case state.job_fn.(cur.plan_job) do
      :running ->
        if DateTime.compare(now, cur.plan_deadline) == :lt do
          schedule_check(state)
        else
          state.kill_fn.(cur.plan_job)

          conclude_plan(
            state,
            nil,
            "the plan job did not end within #{state.plan_minutes} min and was stopped"
          )
        end

      {:ended, text} ->
        conclude_plan(state, text, nil)
    end
  end

  defp do_step(%{current: cur} = state, :follow) do
    now = state.now_fn.()

    became =
      Enum.map(
        dispatched(cur.items),
        &Map.put(&1, "became", safe_trace_state(state, &1["trace_id"]))
      )

    settled? =
      Enum.all?(
        became,
        &(&1["became"]["state"] in ["closed", "held_by_change", "held_by_workshop"])
      )

    if settled? or DateTime.compare(now, cur.follow_deadline) != :lt do
      followed = %{
        "settled" => settled?,
        "items" => Enum.map(became, &Map.take(&1, ["row", "response", "trace_id", "became"]))
      }

      emit(state, "session_followed", Map.put(followed, "session_id", cur.id))
      advance(%{state | current: %{cur | followed: followed}}, :readback)
    else
      schedule_check(%{
        state
        | current: %{cur | followed: %{"settled" => false, "items" => became}}
      })
    end
  end

  defp do_step(%{current: cur} = state, :readback) do
    tick =
      try do
        state.ledger_tick_fn.()
      rescue
        e -> %{"error" => Exception.message(e)}
      catch
        :exit, r -> %{"error" => inspect(r) |> String.slice(0, 200)}
      end

    before = changes_by_id(get_in(cur.snapshot || %{}, ["changes", "rows"]) || [])

    {moved, after_status} =
      case safe_changes(state) do
        {:ok, list} ->
          now_by_id =
            Map.new(
              list,
              &{to_string(Survey.field(&1, :id)), to_string(Survey.field(&1, :status))}
            )

          moved =
            Enum.flat_map(before, fn {id, was} ->
              case Map.get(now_by_id, id) do
                nil -> []
                ^was -> []
                is -> [%{"change_id" => id, "from" => was, "to" => is}]
              end
            end)

          {moved, "read"}

        {:error, r} ->
          {[], "not read: " <> (inspect(r) |> String.slice(0, 200))}
      end

    readback = %{
      "tick" => Crane.JsonSafe.sanitize(tick),
      "moved" => moved,
      "changes_after" => after_status
    }

    emit(state, "session_readback", Map.put(readback, "session_id", cur.id))
    advance(%{state | current: %{cur | readback: readback}}, :report)
  end

  defp do_step(%{current: cur} = state, :report) do
    session = report_input(cur, state)

    delivery =
      case state.report_fn.(session, rows_or_empty(state)) do
        {:ok, path, delivered} ->
          %{"path" => path, "delivery" => Crane.JsonSafe.sanitize(delivered)}

        {:error, r} ->
          %{"path" => nil, "error" => inspect(r) |> String.slice(0, 300)}

        other ->
          %{"path" => nil, "error" => inspect(other) |> String.slice(0, 300)}
      end

    emit(
      state,
      "session_reported",
      Map.merge(delivery, %{"session_id" => cur.id, "stopped" => cur.stopped})
    )

    %{state | current: nil}
  end

  defp advance(%{current: cur} = state, phase) do
    send(self(), :step)
    %{state | current: %{cur | phase: phase}}
  end

  defp stop(%{current: cur} = state, reason) do
    stopped = %{"at_phase" => to_string(cur.phase), "reason" => reason}
    emit(state, "session_stopped", Map.put(stopped, "session_id", cur.id))
    Logger.warning("[evolution_session] #{cur.id} stopped in #{cur.phase}: #{reason}")

    if cur.phase == :report do
      %{state | current: nil}
    else
      advance(%{state | current: %{cur | stopped: stopped}}, :report)
    end
  end

  defp conclude_plan(%{current: cur} = state, text, problem) do
    ids = Survey.ids(cur.snapshot)

    plan =
      cond do
        is_binary(problem) ->
          %{"parsed" => false, "items" => [], "reason" => problem}

        not is_binary(text) or String.trim(text) == "" ->
          %{"parsed" => false, "items" => [], "reason" => "the plan job left no result text"}

        true ->
          case parse_plan(text) do
            {:ok, raw} ->
              %{
                "parsed" => true,
                "note" => clip(raw["note"], 500),
                "items" =>
                  check_plan(raw["items"], ids,
                    max_items: state.max_items,
                    actor_fn: state.actor_fn
                  )
              }

            {:error, why} ->
              %{"parsed" => false, "items" => [], "reason" => why, "raw" => clip(text, @raw_clip)}
          end
      end

    plan = Map.put(plan, "plan_job", cur.plan_job)

    emit(
      state,
      "session_planned",
      Map.merge(plan, %{
        "session_id" => cur.id,
        "refused" => Enum.count(plan["items"], &(&1["status"] == "refused"))
      })
    )

    cur = %{cur | plan: plan}
    valid = Enum.filter(plan["items"], &(&1["status"] == "valid"))

    cond do
      valid == [] ->
        advance(%{state | current: cur}, :readback)

      cur.mode != :enact ->
        items =
          Enum.map(
            valid,
            &record_item(
              state,
              cur,
              Map.merge(&1, %{"outcome" => "observed", "detail" => would(&1)})
            )
          )

        advance(%{state | current: %{cur | items: items}}, :readback)

      state.freeze_fn.() ->
        stop(
          %{state | current: cur},
          "an auditor freeze stood before dispatch: nothing was dispatched"
        )

      true ->
        items = Enum.map(valid, &record_item(state, cur, dispatch(state, cur, &1)))

        if dispatched(items) == [] do
          advance(%{state | current: %{cur | items: items}}, :readback)
        else
          deadline = DateTime.add(state.now_fn.(), state.follow_minutes * 60, :second)
          advance(%{state | current: %{cur | items: items, follow_deadline: deadline}}, :follow)
        end
    end
  end

  defp record_item(state, cur, item) do
    emit(state, "session_item", Map.put(item, "session_id", cur.id))
    item
  end

  defp dispatched(items),
    do:
      Enum.filter(
        items,
        &(is_binary(&1["trace_id"]) and &1["outcome"] in ["boosted", "opened", "recurred"])
      )

  def plan_payload(session_id, digest, max_items) do
    %{
      "goal" => goal(session_id, digest, max_items),
      "max_steps" => @plan_steps,
      "channel" => @channel,
      "actor_id" => @actor,
      "dialogue" => false,
      "frame" => "session:plan",
      "evolution_session" => session_id,
      "correlation_root" => "evolution:" <> session_id,
      "attribution" => %{role: :scheduled, channel: @channel},
      "routing_profile" => "stronger",
      "constraints" => %{"max_tool_calls" => 0}
    }
  end

  def goal(session_id, digest, max_items) do
    """
    Evolution session #{session_id}: plan today's improvement of crane from the survey below.

    The runtime took this survey of crane's own backlog a moment ago, with no model calls. Every row starts with its id: T = an open need (a trace), F = a recurring tool-failure family, C = a change waiting at its door, M = an embedded routine form, E = an open experiment, B = a build item crane cannot yet work itself. Plan from these rows only.

    #{digest}

    The rule of this session:
    - Choose at most #{max_items} items. Fewer is fine; none is fine.
    - Each item cites ONE id from the survey above. An id that is not in the survey is refused.
    - Each item names one response:
      gradient: raise the need's stimulus and let whoever holds it answer (T, F or B rows);
      convene: raise it to the workshop tier, for a need that one actor alone has not closed (T, F or B rows);
      code: send it to code-author as a tracked need for a code change (T, F or B rows);
      test_first: name the actor whose own experiment would settle it, in the field "actor" (T, F or B rows);
      drop: leave it today, with the reason (any row).
    - C, M and E rows are context: the only response they take is drop.
    - A row marked NOT AN ITEM (the refusal already works, under the bar, not a text problem) takes only drop. A section marked UNREAD says nothing about what exists.
    - You never name who must act on gradient, convene or code: the runtime's gradient decides who answers.
    - Prefer the smallest change that removes a measured cost, and say which number in the row it would move.

    How to end: call done with status "success" and put ONLY this JSON object in the result parameter, nothing before or after it:
    {"items":[{"id":"T1","response":"gradient","why":"<one sentence naming the number in the row this would move>"}],"note":"<one sentence on what you left and why>"}
    For test_first add "actor":"<actor id>" to the item. If nothing in the survey should be acted on today, end with {"items":[],"note":"<why>"}.
    """
  end

  @spec parse_plan(String.t()) :: {:ok, map()} | {:error, String.t()}
  def parse_plan(text) when is_binary(text) do
    candidates =
      (Regex.scan(~r/```(?:json)?\s*(\{.*?\})\s*```/s, text) |> Enum.map(&Enum.at(&1, 1))) ++
        outermost(text)

    Enum.find_value(
      candidates,
      {:error, "no JSON object with an \"items\" list in the result"},
      fn c ->
        case Jason.decode(c) do
          {:ok, %{"items" => items} = m} when is_list(items) -> {:ok, m}
          {:ok, %{"items" => _}} -> {:error, "\"items\" is not a list"}
          _ -> nil
        end
      end
    )
  end

  def parse_plan(_), do: {:error, "the result is not text"}

  defp outermost(text) do
    case {:binary.match(text, "{"), :binary.matches(text, "}")} do
      {{a, _}, [_ | _] = closes} ->
        {b, _} = List.last(closes)
        if b > a, do: [binary_part(text, a, b - a + 1)], else: []

      _ ->
        []
    end
  end

  @spec check_plan(term(), map(), keyword()) :: [map()]
  def check_plan(items, ids, opts \\ []) do
    max = Keyword.get(opts, :max_items, 3)
    actor_fn = Keyword.get(opts, :actor_fn, fn _ -> true end)

    items
    |> List.wrap()
    |> Enum.with_index()
    |> Enum.map_reduce(MapSet.new(), fn {item, i}, seen ->
      checked = check_item(item, i, ids, max, actor_fn, seen)
      seen = if checked["status"] == "valid", do: MapSet.put(seen, checked["row"]), else: seen
      {checked, seen}
    end)
    |> elem(0)
  end

  defp check_item(item, i, ids, max, actor_fn, seen) when is_map(item) do
    row = item["id"]
    resp = item["response"]
    why = if is_binary(item["why"]), do: clip(String.trim(item["why"]), 300), else: nil
    actor = item["actor"]

    base = %{
      "row" => if(is_binary(row), do: clip(row, 40), else: clip(inspect(row), 40)),
      "response" => if(is_binary(resp), do: clip(resp, 40), else: clip(inspect(resp), 40)),
      "why" => if(is_binary(item["why"]), do: why, else: nil),
      "actor" => if(is_binary(actor), do: clip(actor, 80), else: nil)
    }

    reason =
      cond do
        i >= max ->
          "over the session's item cap (#{max})"

        not is_binary(row) ->
          "cites no row id"

        not Map.has_key?(ids, row) ->
          "cites #{row}, which is not a row of this survey"

        resp not in @responses ->
          "response #{inspect(resp)} is not one of #{Enum.join(@responses, ", ")}"

        MapSet.member?(seen, row) ->
          "#{row} was already chosen by an earlier item"

        true ->
          row_rule(ids[row], resp, why, actor, actor_fn)
      end

    if reason,
      do: Map.merge(base, %{"status" => "refused", "reason" => reason}),
      else: Map.merge(base, %{"status" => "valid", "section" => elem(ids[row], 0)})
  end

  defp check_item(item, _i, _ids, _max, _actor_fn, _seen),
    do: %{
      "row" => inspect(item) |> String.slice(0, 40),
      "status" => "refused",
      "reason" => "the item is not an object"
    }

  defp row_rule(_, "drop", why, _, _) when why in [nil, ""], do: "drop needs a reason (\"why\")"
  defp row_rule(_, "drop", _, _, _), do: nil

  defp row_rule({sec, r}, resp, why_given, actor, actor_fn)
       when sec in ["traces", "fix_families", "build_items"] do
    if (r["origin"] || "external") == "external" and
         (sec != "traces" or resp in ["code", "test_first"]),
       do:
         "#{r["id"]} has open-channel origin: raise its stimulus (gradient or convene on a trace) or drop it; #{resp} would open a new need from it",
       else: row_rule_trusted({sec, r}, resp, why_given, actor, actor_fn)
  end

  defp row_rule(row, resp, why_given, actor, actor_fn),
    do: row_rule_trusted(row, resp, why_given, actor, actor_fn)

  defp row_rule_trusted({sec, _}, _resp, _why_given, _actor, _actor_fn)
       when sec in ["changes", "forms", "experiments"],
       do: "a #{sec} row is context: the session does not move it (only drop)"

  defp row_rule_trusted(
         {"fix_families", %{"offerable" => false} = r},
         _resp,
         _why_given,
         _actor,
         _actor_fn
       ),
       do: "#{r["id"]} is not an item: #{r["bar"]}"

  defp row_rule_trusted(_, "test_first", _why_given, actor, actor_fn) do
    cond do
      not is_binary(actor) or actor == "" -> "test_first names no actor (field \"actor\")"
      actor in @never_named -> "#{actor} cannot be named for an own-jobs experiment"
      not safe_actor?(actor_fn, actor) -> "#{actor} is not an actor in the directory"
      true -> nil
    end
  end

  defp row_rule_trusted(_, _resp, _why_given, _actor, _actor_fn), do: nil

  defp safe_actor?(fun, actor) do
    fun.(actor) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp would(%{"response" => "drop"}), do: "dropped with the steward's reason"

  defp would(%{"section" => "traces", "response" => "gradient"}),
    do: "would boost the trace's stimulus by one δ"

  defp would(%{"section" => "traces", "response" => "convene"}),
    do: "would boost the trace to the workshop tier (s > 4δ)"

  defp would(%{"response" => "code"}), do: "would open a gap:code trace addressed to code-author"

  defp would(%{"response" => "test_first", "actor" => a}),
    do: "would open an improvement trace addressed to #{a} asking for an own-jobs experiment"

  defp would(%{"response" => r}), do: "would open an improvement trace (#{r})"

  defp dispatch(_state, _cur, %{"response" => "drop"} = item),
    do: Map.put(item, "outcome", "dropped")

  defp dispatch(state, cur, %{"row" => row_id} = item) do
    {sec, row} = Survey.ids(cur.snapshot)[row_id]
    why = item["why"] || ""
    item = Map.put(item, "origin", row["origin"] || "external")

    case {sec, item["response"]} do
      {"traces", "gradient"} ->
        boost(state, item, row["trace_id"], 1, why)

      {"traces", "convene"} ->
        boost(state, item, row["trace_id"], convene_deltas(row["s"]), why)

      {_, "code"} ->
        open(state, cur, item, "gap:code", key_for(sec, row, "code"), facts(sec, row), [
          "code-author"
        ])

      {_, "test_first"} ->
        actor = item["actor"]

        text =
          clip(
            "Before a change is kept, test it on your own next jobs: open an own-jobs experiment (evolve door=experiment) whose outcome would settle this. " <>
              facts(sec, row),
            400
          )

        open(state, cur, item, "improvement", key_for(sec, row, "test_first:" <> actor), text, [
          actor
        ])

      {_, resp} when resp in ["gradient", "convene"] ->
        item =
          open(state, cur, item, "improvement", key_for(sec, row, "need"), facts(sec, row), [])

        if resp == "convene" and item["outcome"] in ["opened", "recurred"] do
          boosted = boost(state, item, item["trace_id"], convene_deltas(item["s"] || 4.0), why)
          Map.merge(boosted, %{"outcome" => item["outcome"], "boost" => boosted["outcome"]})
        else
          item
        end
    end
  end

  def convene_deltas(s) when is_number(s) do
    delta = Crane.Trace.params().delta
    n = trunc(Float.floor((4 * delta - s) / delta)) + 1
    n |> min(4) |> max(1)
  end

  def convene_deltas(_), do: 4

  defp boost(state, item, trace_id, deltas, why) do
    detail =
      try do
        state.boost_fn.(trace_id, deltas, @actor, why)
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :exit, r -> {:error, {:exit, r}}
      end

    outcome =
      case detail do
        :ok -> "boosted"
        {:ok, _} -> "boosted"
        {:error, :not_built} -> "skipped: Crane.Trace.boost/4 is not in this build"
        :off -> "skipped: trace_mode is off"
        other -> "failed: " <> (inspect(other) |> String.slice(0, 200))
      end

    Map.merge(item, %{"trace_id" => trace_id, "deltas" => deltas, "outcome" => outcome})
  end

  defp open(state, cur, item, kind, key, text, candidates) do
    attrs = %{
      key: key,
      text: text,
      candidates: candidates,
      written_by: @actor,
      origin: Map.get(item, "origin") || "external",
      source: %{
        "session" => cur.id,
        "row" => item["row"],
        "response" => item["response"],
        "why" => item["why"]
      }
    }

    result =
      try do
        state.open_fn.(kind, attrs)
      rescue
        e -> {:error, Exception.message(e)}
      catch
        :exit, r -> {:error, {:exit, r}}
      end

    case result do
      {:ok, t, how} when how in [:opened, :recurred] ->
        Map.merge(item, %{
          "trace_kind" => kind,
          "trace_key" => key,
          "trace_id" => Survey.field(t, :id),
          "outcome" => to_string(how),
          "s" => safe_stimulus(t)
        })

      :off ->
        Map.merge(item, %{
          "trace_kind" => kind,
          "trace_key" => key,
          "outcome" => "skipped: trace_mode is off"
        })

      other ->
        Map.merge(item, %{
          "trace_kind" => kind,
          "trace_key" => key,
          "outcome" => "failed: " <> (inspect(other) |> String.slice(0, 200))
        })
    end
  end

  defp safe_stimulus(t) do
    Crane.Trace.stimulus(%{
      recurrences: Survey.field(t, :recurrences) || 0,
      waiting_on: List.wrap(Survey.field(t, :waiting_on)),
      opened_at: Survey.field(t, :opened_at)
    })
  rescue
    _ -> nil
  end

  defp key_for("fix_families", row, what), do: "#{what}:fix:#{row["key"]}"
  defp key_for("build_items", row, what), do: "#{what}:build:#{row["item_id"]}"
  defp key_for("traces", row, what), do: "#{what}:trace:#{row["trace_id"]}"

  @doc false
  def facts("fix_families", r) do
    clip(
      "Tool failure family #{r["key"]} (#{r["class"]}): #{r["failures"]} failures in #{r["jobs"]} jobs in 28 days, " <>
        "repaired at the next call #{r["repaired"]} of #{r["failures"]}, about #{r["calls_per_week"]} model calls a week; " <>
        "#{r["layer"]}. The failing calls' own rows: #{Enum.join(List.wrap(r["job_ids"]), ", ")}.",
      400
    )
  end

  def facts("build_items", r),
    do: clip("Board item #{r["item_id"]} (#{r["source_id"]}): #{r["title"]}", 400)

  def facts("traces", r),
    do:
      clip(
        "Trace #{r["trace_id"]} (#{r["kind"]}, key #{r["key"]}), stimulus #{r["s"]}, open #{r["age_hours"]} h: #{r["text"]}",
        400
      )

  defp safe_trace_state(state, trace_id) do
    state.trace_fn.(trace_id)
  rescue
    e -> %{"state" => "not_read", "reason" => Exception.message(e)}
  catch
    :exit, r -> %{"state" => "not_read", "reason" => inspect(r) |> String.slice(0, 200)}
  end

  @doc false
  def default_trace(trace_id) do
    case Crane.Trace.Router.get(trace_id) do
      nil ->
        %{"state" => "closed"}

      t ->
        holder = Survey.field(t, :claimed_by)

        changes =
          if function_exported?(Crane.Evolution.Ledger, :for_trace, 1),
            do:
              Crane.Evolution.Ledger.for_trace(trace_id)
              |> Enum.map(
                &%{"change_id" => Survey.field(&1, :id), "status" => Survey.field(&1, :status)}
              ),
            else: []

        st =
          cond do
            is_binary(holder) and String.starts_with?(holder, "change:") -> "held_by_change"
            is_binary(holder) and String.starts_with?(holder, "workshop:") -> "held_by_workshop"
            is_binary(holder) -> "claimed"
            true -> "open"
          end

        %{
          "state" => st,
          "holder" => holder,
          "attempted" => length(List.wrap(Survey.field(t, :attempted))),
          "changes" => changes
        }
    end
  end

  defp report_input(cur, _state) do
    %{
      "session_id" => cur.id,
      "date" => Date.to_iso8601(DateTime.to_date(cur.started_at)),
      "trigger" => cur.trigger,
      "by" => cur.by,
      "mode" => to_string(cur.mode),
      "started_at" => DateTime.to_iso8601(cur.started_at),
      "snapshot" => cur.snapshot,
      "plan" => cur.plan,
      "items" => cur.items,
      "followed" => cur.followed,
      "readback" => cur.readback,
      "stopped" => cur.stopped,
      "earlier_stops" => cur.earlier_stops
    }
  end

  defp default_report(session, rows) do
    with {:ok, path} <- Report.write(session) do
      {:ok, path, Report.deliver(session, path, rows: rows)}
    end
  end

  defp recover(state) do
    case rows(state) do
      {:ok, rows} ->
        for id <- dangling(rows) do
          phase =
            rows
            |> Enum.find(&(&1.payload["session_id"] == id and &1.type == "session_phase"))
            |> then(&(&1 && &1.payload["phase"]))

          emit(state, "session_stopped", %{
            "session_id" => id,
            "at_phase" => phase || "unknown",
            "reason" => "the node restarted or the session process stopped before it reported"
          })
        end

        state

      {:error, _} ->
        state
    end
  end

  defp dangling(rows) do
    ended =
      for %{type: t, payload: %{"session_id" => id}} <- rows,
          t in ["session_reported", "session_stopped"],
          into: MapSet.new(),
          do: id

    for %{type: "session_started", payload: %{"session_id" => id}} <- rows,
        not MapSet.member?(ended, id),
        uniq: true,
        do: id
  end

  defp unreported_stops(rows) do
    rows
    |> Enum.take_while(&(&1.type != "session_reported"))
    |> Enum.filter(&(&1.type == "session_stopped"))
    |> Enum.map(&Map.take(&1.payload, ["session_id", "at_phase", "reason"]))
  end

  defp yesterday_jobs(rows, now) do
    y = Date.add(DateTime.to_date(now), -1)

    for %{type: "session_phase", payload: %{"phase" => "plan", "job_id" => j}} = e <- rows,
        day_of(e.at) == y,
        do: j
  end

  defp schedule_wake(state) do
    if state.wake_timer, do: Process.cancel_timer(state.wake_timer)
    now = state.now_fn.()
    at = next_slot_at(now, state.slot)
    timer = Process.send_after(self(), :wake, DateTime.diff(at, now, :millisecond))
    %{state | wake_timer: timer, next_wake_at: at}
  end

  defp next_slot_at(now, {h, m}) do
    slot = DateTime.new!(DateTime.to_date(now), Time.new!(h, m, 0), "Etc/UTC")

    if DateTime.diff(slot, now, :second) >= 60,
      do: slot,
      else: DateTime.add(slot, 86_400, :second)
  end

  defp schedule_check(state) do
    if state.check_timer, do: Process.cancel_timer(state.check_timer)
    %{state | check_timer: Process.send_after(self(), :check, state.poll_ms)}
  end

  defp rows(state) do
    case state.fetch.(@stream, @rows_read) do
      {:ok, events, _} -> {:ok, events}
      {:error, r} -> {:error, r}
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp rows_or_empty(state) do
    case rows(state) do
      {:ok, r} -> r
      _ -> :not_read
    end
  end

  defp emit(state, type, payload) do
    state.append.(@stream, type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[evolution_session] #{type} record failed: #{Exception.message(e)}")
      :ok
  end

  defp default_frozen? do
    Crane.Auditor.Freeze.active?()
  rescue
    _ -> false
  end

  defp default_enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  defp default_kill(job_id) do
    Crane.JobQueue.kill_job(
      job_id,
      :evolution_session,
      "the evolution session's plan deadline passed"
    )
  catch
    :exit, _ -> :ok
  end

  @doc false
  def default_job(job_id) do
    events = Crane.EventLog.recent("job:" <> job_id, 2_000)

    case Enum.find(events, &(&1.type in ["done", "error", "killed"])) do
      nil ->
        alive? = Registry.lookup(Crane.JobRegistry, job_id) != []
        if alive? or events == [], do: :running, else: {:ended, nil}

      %{type: "done", payload: p} ->
        {:ended,
         Crane.Governance.SpawnProposal.Triage.result_text(job_id) || stored_result(p["result"])}

      _ ->
        {:ended, nil}
    end
  end

  @doc false
  def stored_result(text) when is_binary(text) do
    case Code.string_to_quoted(text, existing_atoms_only: true) do
      {:ok, {:%{}, _, kv}} when is_list(kv) -> find_result(kv)
      {:ok, s} when is_binary(s) -> s
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def stored_result(_), do: nil

  defp find_result(kv) do
    case Keyword.get(kv, :result) do
      s when is_binary(s) -> s
      {:%{}, _, inner} when is_list(inner) -> find_result(inner)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp default_boost(trace_id, deltas, by, why) do
    if Code.ensure_loaded?(Crane.Trace) and function_exported?(Crane.Trace, :boost, 4),
      do: apply(Crane.Trace, :boost, [trace_id, deltas, by, why]),
      else: {:error, :not_built}
  end

  defp default_actor?(id), do: is_map(Crane.ExpertiseDirectoryServer.get_soul(id))

  defp default_ledger_tick do
    if function_exported?(Crane.Evolution.Ledger, :tick, 0),
      do: Crane.Evolution.Ledger.tick(),
      else: %{"skipped" => "Crane.Evolution.Ledger.tick/0 is not in this build"}
  end

  defp default_changes do
    if function_exported?(Crane.Evolution.Ledger, :list, 1),
      do: {:ok, Crane.Evolution.Ledger.list(%{})},
      else: {:error, :not_built}
  end

  defp safe_changes(state) do
    state.changes_fn.()
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, r -> {:error, {:exit, r}}
  end

  defp changes_by_id(rows),
    do: Map.new(rows, &{to_string(&1["change_id"]), to_string(&1["status"])})

  defp clip(nil, _), do: nil
  defp clip(t, n) when is_binary(t), do: Survey.clip(t, n)
  defp clip(t, n), do: Survey.clip(inspect(t), n)

  defp day_of(%DateTime{} = d), do: DateTime.to_date(d)
  defp day_of(%NaiveDateTime{} = d), do: NaiveDateTime.to_date(d)

  defp day_of(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> DateTime.to_date(d)
      _ -> nil
    end
  end

  defp day_of(_), do: nil

  defp iso(%DateTime{} = d), do: DateTime.to_iso8601(d)
  defp iso(other), do: other

  defp format_slot({h, m}), do: :io_lib.format("~2..0B:~2..0B", [h, m]) |> to_string()
  defp format_slot(other), do: inspect(other)
end
