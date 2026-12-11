# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace.Router do
  @moduledoc """
  Router process for traces, the open items that actors claim, work on, pass on, and close.
  Trace state lives in ETS tables for traces, per-actor theta and trail scores, offers,
  perceived entries, and cached discovery verdicts, and changes are made through GenServer
  calls and casts. Discovery verdicts are refreshed once they exceed a time-to-live that is
  spread randomly. An actor counts as having learned a kind when its theta is within the
  discovery ceiling. Step budgets for each trace kind come from a fixed table with a default.
  - open/2 and close/3 create and resolve traces
  - claim/5 and request_close/6 let an actor take up a trace and propose closing it
  - hold_for/5 and boost/5 set a hold and adjust scores on a trace
  - tick/1 runs periodic work, including discovery refresh
  - frame_steps/1 returns the step budget for a trace kind
  """

  use GenServer
  require Logger

  alias Crane.Governance.StimulusLaw
  alias Crane.Trace
  alias Crane.Trace.Activation
  alias Crane.Trace.Allowance
  alias Crane.Trace.Animation
  alias Crane.Trace.Staffing

  @table :crane_traces
  @theta_table :crane_trace_theta
  @offer_table :crane_trace_offers
  @perceived_table :crane_trace_perceived
  @discovery_table :crane_trace_discovery
  @trail_table :crane_trace_trails
  @stagnation_window 5
  @convene_window_s 86_400
  @boosts_per_day 4
  @boosts_kept 8
  @replay_limit 50_000
  @frame_steps %{
    "standing_request" => 2,
    "question" => 6,
    "gap:tool" => 16,
    "gap:skill" => 16,
    "gap:code" => 30,
    "gap:check" => 30,
    "self_review" => 10,
    "routine" => 8
  }
  @default_frame_steps 12

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def open(attrs, server \\ __MODULE__), do: GenServer.call(server, {:open, attrs})

  def close_by(kind, key, resolution \\ %{}, server \\ __MODULE__),
    do: GenServer.call(server, {:close_by, kind, key, resolution})

  def close(id, resolution \\ %{}, server \\ __MODULE__),
    do: GenServer.call(server, {:close, id, resolution})

  def release(kind, key, node, resolution \\ %{}, server \\ __MODULE__),
    do: GenServer.call(server, {:release, kind, key, node, resolution})

  def attempted(kind, key, actor, outcome, server \\ __MODULE__),
    do: GenServer.call(server, {:attempted, kind, key, actor, outcome})

  def claim(id, actor, job_id \\ nil, note \\ nil, server \\ __MODULE__),
    do: GenServer.call(server, {:claim, id, actor, job_id, note})

  def release_claim(id, actor, outcome, note \\ nil, extra \\ %{}, server \\ __MODULE__),
    do: GenServer.call(server, {:release_claim, id, actor, outcome, note, extra || %{}})

  def request_close(id, actor, job_id, resolution, evidence \\ nil, server \\ __MODULE__),
    do: GenServer.call(server, {:request_close, id, actor, job_id, resolution, evidence})

  def pass_on(id, actor, to, why, server \\ __MODULE__),
    do: GenServer.call(server, {:pass_on, id, actor, to, why})

  def frame_steps(kind), do: Map.get(@frame_steps, kind, @default_frame_steps)

  def boost(id, deltas, by, why, server \\ __MODULE__),
    do: GenServer.call(server, {:boost, id, deltas, by, why})

  def hold_for(id, holder, until, why, server \\ __MODULE__),
    do: GenServer.call(server, {:hold_for, id, holder, until, why})

  def release_hold(id, holder, outcome, opts \\ %{}, server \\ __MODULE__),
    do: GenServer.call(server, {:release_hold, id, holder, outcome, Map.new(opts || %{})})

  def close_verified(id, resolution, credits, server \\ __MODULE__),
    do: GenServer.call(server, {:close_verified, id, resolution, credits})

  @spec trail(String.t(), String.t()) :: number()
  def trail(actor, kind) do
    case :ets.lookup(@trail_table, {kind, actor}) do
      [{_, a}] -> a
      _ -> 0
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.trail", e)
      0
  end

  def trails(kind) do
    :ets.match_object(@trail_table, {{kind, :_}, :_})
    |> Map.new(fn {{_, actor}, a} -> {actor, a} end)
  rescue
    e ->
      Crane.FailSoft.record("trace_router.trails", e)
      %{}
  end

  @spec learned(String.t()) :: [String.t()]
  def learned(kind) when is_binary(kind) do
    ceiling = Trace.theta_seed(:discovery)

    :ets.match_object(@theta_table, {{:_, kind}, :_})
    |> Enum.filter(fn {_, theta} -> is_number(theta) and theta <= ceiling end)
    |> Enum.map(fn {{actor, _}, _} -> actor end)
    |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("trace_router.learned", e)
      []
  end

  def learned(_), do: []

  @doc false
  def fold_rows(events) do
    Enum.each(events, fn %{type: type, payload: p} ->
      fold(type, Map.new(p, fn {k, v} -> {to_string(k), v} end))
    end)
  end

  def hold(id, actor, %DateTime{} = until, server \\ __MODULE__),
    do: GenServer.cast(server, {:hold, id, actor, until})

  def tick(server \\ __MODULE__) do
    refreshed = refresh_discovery(server)

    case GenServer.call(server, :tick, 30_000) do
      %{} = summary -> Map.put(summary, :discovery_refreshed, refreshed)
      other -> other
    end
  end

  @spec refresh_discovery(GenServer.server()) :: non_neg_integer()
  def refresh_discovery(server \\ __MODULE__) do
    discovery_fn = GenServer.call(server, :discovery_fn)
    ttl_s = Trace.params().discovery_ttl_hours * 3600
    now = System.system_time(:second)

    list_open()
    |> Enum.filter(
      &(&1.probe != true and is_binary(&1.text) and &1.text != "" and not Trace.claimed?(&1))
    )
    |> Enum.filter(&discovery_stale?(&1.id, now, ttl_s))
    |> Enum.count(fn trace ->
      try do
        verdict = discovery_fn.(trace.text)

        if get(trace.id),
          do: :ets.insert(@discovery_table, {trace.id, {verdict, now - spread(ttl_s)}})

        true
      rescue
        e ->
          Crane.FailSoft.record("trace_router.refresh_discovery", e)
          false
      catch
        kind, reason ->
          Crane.FailSoft.record("trace_router.refresh_discovery", {kind, reason})
          false
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("trace_router.refresh_discovery", e)
      0
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_router.refresh_discovery", {:exit, reason})
      0
  end

  defp discovery_stale?(trace_id, now, ttl_s) do
    case :ets.lookup(@discovery_table, trace_id) do
      [{_, {_verdict, at}}] -> now - at >= ttl_s
      _ -> true
    end
  end

  defp spread(ttl_s) when ttl_s >= 2, do: :rand.uniform(div(ttl_s, 2)) - 1
  defp spread(_ttl_s), do: 0

  def sync(server \\ __MODULE__), do: GenServer.call(server, :sync)

  def adapt(actor, kind, how, server \\ __MODULE__) when how in [:clean, :reopened],
    do: GenServer.call(server, {:adapt, actor, kind, how})

  def get(id) when is_binary(id) do
    case :ets.lookup(@table, id) do
      [{_, t}] -> t
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def get_by(kind, key) do
    :ets.select(@table, [
      {{:_, :"$1"},
       [{:andalso, {:==, {:map_get, :kind, :"$1"}, kind}, {:==, {:map_get, :key, :"$1"}, key}}],
       [:"$1"]}
    ])
    |> List.first()
  rescue
    _ -> nil
  end

  @spec list_open() :: [Trace.t()]
  def list_open do
    :ets.tab2list(@table) |> Enum.map(&elem(&1, 1))
  rescue
    e ->
      Crane.FailSoft.record("trace_router.list_open", e)
      []
  end

  def list_open(kind) when is_binary(kind), do: list_open() |> Enum.filter(&(&1.kind == kind))

  @spec theta(String.t(), String.t(), atom()) :: float()
  def theta(actor, kind, tier) do
    case :ets.lookup(@theta_table, {actor, kind}) do
      [{_, theta}] -> theta
      _ -> Trace.theta_seed(tier)
    end
  rescue
    _ -> Trace.theta_seed(tier)
  end

  def perceived_table, do: @perceived_table

  def census do
    list_open()
    |> Enum.group_by(& &1.kind)
    |> Map.new(fn {kind, ts} ->
      oldest =
        ts |> Enum.map(&Trace.open_hours(&1, DateTime.utc_now())) |> Enum.max(fn -> 0.0 end)

      {kind,
       %{
         open: length(ts),
         probe: Enum.count(ts, & &1.probe),
         oldest_hours: Float.round(oldest * 1.0, 1)
       }}
    end)
  end

  @impl true
  def init(opts) do
    for t <- [
          @table,
          @theta_table,
          @offer_table,
          @perceived_table,
          @discovery_table,
          @trail_table
        ] do
      :ets.new(t, [:named_table, :public, :set, read_concurrency: true])
    end

    Allowance.ensure_table()
    Staffing.ensure_table()
    Crane.Trace.Animation.ensure_table()

    state = %{
      emitter: Keyword.get(opts, :emitter),
      evaluate_opts: Keyword.get(opts, :evaluate_opts),
      animation_opts: Keyword.get(opts, :animation_opts)
    }

    if Keyword.get(opts, :replay, true) and Trace.active?() do
      {open, read} = replay()
      Logger.info("[trace_router] rehydrated #{open} open trace(s) from #{read} row(s)")

      emit(state, "trace_router_rehydrated", %{
        open: open,
        read: read,
        window_cut: read >= @replay_limit,
        limit: @replay_limit
      })
    end

    {:ok, state}
  end

  @impl true
  def handle_call({:open, attrs}, _from, state) do
    reply =
      case Trace.new(attrs) do
        {:error, _} = err ->
          err

        {:ok, fresh} ->
          case get_by(fresh.kind, fresh.key) do
            nil ->
              :ets.insert(@table, {fresh.id, fresh})
              emit(state, "trace_opened", fresh)
              send(self(), {:evaluate, fresh.id, "open"})
              {:ok, fresh, :opened}

            existing ->
              nodes = Enum.uniq(existing.waiting_on ++ fresh.waiting_on)
              detected = Enum.uniq(existing.detected_by ++ fresh.detected_by)

              recurred = %{
                existing
                | recurrences: existing.recurrences + 1,
                  waiting_on: nodes,
                  detected_by: detected
              }

              :ets.insert(@table, {recurred.id, recurred})

              emit(state, "trace_recurred", %{
                id: recurred.id,
                kind: recurred.kind,
                key: recurred.key,
                recurrences: recurred.recurrences,
                waiting_on: nodes,
                by: fresh.written_by,
                job_id: fresh.source["job_id"],
                probe: recurred.probe
              })

              send(self(), {:evaluate, recurred.id, "recurrence"})
              {:ok, recurred, :recurred}
          end
      end

    {:reply, reply, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.open", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:close_by, kind, key, resolution}, _from, state) do
    case get_by(kind, key) do
      nil -> {:reply, {:error, :not_found}, state}
      trace -> {:reply, do_close(state, trace, resolution), state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.close_by", e)
      {:reply, {:error, :not_found}, state}
  end

  def handle_call({:close, id, resolution}, _from, state) do
    case get(id) do
      nil -> {:reply, {:error, :not_found}, state}
      trace -> {:reply, do_close(state, trace, resolution), state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.close", e)
      {:reply, {:error, :not_found}, state}
  end

  def handle_call({:release, kind, key, node, resolution}, _from, state) do
    case get_by(kind, key) do
      nil ->
        {:reply, {:error, :not_found}, state}

      trace ->
        remaining = List.delete(trace.waiting_on, node)
        updated = %{trace | waiting_on: remaining}
        :ets.insert(@table, {updated.id, updated})

        emit(state, "trace_released", %{
          id: updated.id,
          kind: kind,
          key: key,
          node: node,
          remaining: remaining
        })

        if remaining == [] do
          {:reply, do_close(state, updated, Map.put_new(resolution, :by, node)), state}
        else
          {:reply, :ok, state}
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.release", e)
      {:reply, {:error, :not_found}, state}
  end

  def handle_call({:attempted, kind, key, actor, outcome}, _from, state) do
    case get_by(kind, key) do
      nil ->
        {:reply, {:error, :not_found}, state}

      trace ->
        mark = %{actor: actor, at: DateTime.to_iso8601(DateTime.utc_now()), outcome: outcome}

        updated = %{
          trace
          | attempted: trace.attempted ++ [mark],
            status: "open",
            claimed_by: nil,
            claim_expires_at: nil
        }

        :ets.insert(@table, {updated.id, updated})

        emit(
          state,
          "trace_attempted",
          Map.merge(mark, %{
            id: updated.id,
            kind: kind,
            key: key,
            attempts: length(updated.attempted)
          })
        )

        send(self(), {:evaluate, updated.id, "attempted"})
        {:reply, :ok, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.attempted", e)
      {:reply, {:error, :not_found}, state}
  end

  def handle_call({:claim, id, actor, job_id, note}, _from, state) do
    now = DateTime.utc_now()

    case get(id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %{claimed_by: holder} = trace when is_binary(holder) and holder != actor ->
        if Trace.claimed?(trace, now),
          do: {:reply, {:error, {:claimed, holder}}, state},
          else: {:reply, do_claim(state, trace, actor, job_id, note, now), state}

      trace ->
        {:reply, do_claim(state, trace, actor, job_id, note, now), state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.claim", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:release_claim, id, actor, outcome, note, extra}, _from, state) do
    case get(id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %{status: "claimed", claimed_by: ^actor} = trace ->
        found =
          if extra[:found_nothing] == true or extra["found_nothing"] == true,
            do: %{found_nothing: true},
            else: %{}

        mark =
          Map.merge(
            %{
              actor: actor,
              at: DateTime.to_iso8601(DateTime.utc_now()),
              outcome: outcome,
              note: note
            },
            found
          )

        release_with_mark(state, trace, mark)
        Animation.note_ending(id, actor, "released")
        send(self(), {:evaluate, id, "attempted"})
        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :not_holder}, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.release_claim", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:request_close, id, actor, job_id, resolution, evidence}, _from, state) do
    case get(id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %{status: "claimed", claimed_by: ^actor} = trace ->
        req = %{
          actor: actor,
          job_id: job_id,
          resolution: resolution,
          evidence: evidence,
          at: DateTime.to_iso8601(DateTime.utc_now())
        }

        :ets.insert(@table, {id, Map.put(trace, :close_request, req)})

        emit(
          state,
          "trace_close_requested",
          Map.merge(req, %{trace_id: id, kind: trace.kind, key: trace.key})
        )

        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :not_holder}, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.request_close", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:pass_on, id, actor, to, why}, _from, state) do
    case get(id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %{status: "claimed", claimed_by: ^actor} = trace ->
        mark = %{
          actor: actor,
          at: DateTime.to_iso8601(DateTime.utc_now()),
          outcome: "passed_on",
          note: why,
          to: to
        }

        updated =
          release_with_mark(
            state,
            %{trace | candidates: Enum.uniq(trace.candidates ++ [to])},
            mark
          )

        emit(state, "trace_passed_on", %{
          trace_id: id,
          kind: trace.kind,
          key: trace.key,
          from: actor,
          to: to,
          why: why,
          candidates: updated.candidates
        })

        Animation.note_ending(id, actor, "passed_on")
        send(self(), {:evaluate, id, "passed_on"})
        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :not_holder}, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.pass_on", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:boost, id, deltas, by, why}, _from, state) do
    now = DateTime.utc_now()
    today = Allowance.day(now)

    case get(id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      _trace when not (is_integer(deltas) and deltas in 1..4) ->
        {:reply, {:error, :bad_deltas}, state}

      trace ->
        boosts = Map.get(trace, :boosts, [])

        if Enum.count(boosts, &(Allowance.day(&1[:at] || &1["at"]) == today)) >= @boosts_per_day do
          {:reply, {:error, :boost_cap}, state}
        else
          entry = %{at: DateTime.to_iso8601(now), deltas: deltas, by: by}

          updated =
            trace
            |> Map.put(:recurrences, trace.recurrences + deltas)
            |> Map.put(:boosts, Enum.take(boosts ++ [entry], -@boosts_kept))

          :ets.insert(@table, {id, updated})

          emit(state, "trace_boosted", %{
            trace_id: id,
            kind: trace.kind,
            key: trace.key,
            deltas: deltas,
            by: by,
            why: why,
            recurrences: updated.recurrences,
            at: entry.at
          })

          send(self(), {:evaluate, id, "boost"})
          {:reply, {:ok, updated}, state}
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.boost", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:hold_for, id, holder, until, why}, _from, state) do
    now = DateTime.utc_now()

    with true <- Trace.hold_holder?(holder) || {:error, :not_a_hold},
         {:ok, until_dt} <- until_dt(until),
         %{} = trace <- get(id) || {:error, :not_found},
         :ok <- hold_free(trace, holder, now) do
      {:reply, {:ok, put_hold(state, trace, holder, until_dt, why)}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.hold_for", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:release_hold, id, holder, outcome, opts}, _from, state) do
    case get(id) do
      nil ->
        {:reply, {:error, :not_found}, state}

      %{status: "claimed", claimed_by: ^holder} = trace ->
        mark = opts[:mark] || opts["mark"]
        mark_actor = is_map(mark) && (mark[:actor] || mark["actor"])

        opened = %{
          Map.drop(trace, [:close_request, :hold])
          | status: "open",
            claimed_by: nil,
            claim_expires_at: nil
        }

        emit(state, "trace_hold_released", %{
          trace_id: id,
          kind: trace.kind,
          key: trace.key,
          holder: holder,
          outcome: outcome,
          mark_actor: if(is_binary(mark_actor), do: mark_actor)
        })

        updated =
          if is_binary(mark_actor) do
            m = %{
              actor: mark_actor,
              at: DateTime.to_iso8601(DateTime.utc_now()),
              outcome: to_string(mark[:outcome] || mark["outcome"] || outcome)
            }

            marked = %{opened | attempted: opened.attempted ++ [m]}

            emit(
              state,
              "trace_attempted",
              Map.merge(m, %{
                id: id,
                kind: trace.kind,
                key: trace.key,
                attempts: length(marked.attempted)
              })
            )

            marked
          else
            opened
          end

        :ets.insert(@table, {id, updated})
        send(self(), {:evaluate, id, "hold_released"})
        {:reply, :ok, state}

      _ ->
        {:reply, {:error, :not_holder}, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.release_hold", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call({:close_verified, id, resolution, credits}, _from, state) do
    res = Map.new(resolution, fn {k, v} -> {to_string(k), v} end)
    verified_by = res["verified_by"]

    trace = get(id)

    cond do
      not (is_binary(verified_by) and String.starts_with?(verified_by, "door:")) ->
        {:reply, {:error, :not_door_verified}, state}

      trace == nil ->
        {:reply, {:error, :not_found}, state}

      true ->
        now = DateTime.utc_now()
        :ok = do_close(state, trace, res)
        credited = Enum.flat_map(List.wrap(credits), &credit(state, trace, &1, now))
        if credited != [], do: Allowance.earn(id, now)
        {:reply, :ok, state}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.close_verified", e)
      {:reply, {:error, :failed}, state}
  end

  def handle_call(:discovery_fn, _from, state) do
    opts = state.evaluate_opts || Application.get_env(:crane, :trace_evaluate_opts, [])
    {:reply, Keyword.get(opts, :discovery_fn, &Activation.default_discovery/1), state}
  end

  def handle_call(:tick, _from, state) do
    now = DateTime.utc_now()
    expired = expire_claims(state, now)

    rows =
      for trace <- list_open() |> Enum.sort_by(&(-Trace.stimulus(&1, now))) do
        evaluate_and_record(state, trace, "tick")
      end

    summary = %{
      examined: length(rows),
      open: length(rows),
      offered: Enum.count(rows, &(&1 == :recorded)),
      would_activate: Enum.count(rows, &(&1 in [:would_activate, :animating])),
      animating: Enum.count(rows, &(&1 == :animating)),
      claimed: Enum.count(rows, &(&1 == :claimed)),
      expired_claims: expired,
      mode: to_string(Trace.mode()),
      triage_animation: to_string(Trace.triage_animation())
    }

    {:reply, summary, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.tick", e)
      {:reply, %{error: Exception.message(e)}, state}
  end

  def handle_call(:sync, _from, state), do: {:reply, :ok, state}

  def handle_call({:adapt, actor, kind, how}, _from, state) do
    {:reply, {:ok, do_adapt(state, actor, kind, how)}, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.adapt", e)
      {:reply, {:error, :failed}, state}
  end

  @impl true
  def handle_info({:evaluate, id, occasion}, state) do
    case get(id) do
      nil -> :ok
      trace -> evaluate_and_record(state, trace, occasion)
    end

    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp ws_id(%{id: id}), do: id
  defp ws_id(%{"id" => id}), do: id
  defp ws_id(_), do: nil

  @impl true
  def handle_cast({:activation_started, id, actor, job_id, info}, state) do
    Crane.Trace.Animation.stamp_activation(id, actor, job_id)
    trace = get(id)

    at_ms =
      (Crane.Trace.Animation.activation_for(id, actor) || %{})[:at_ms] ||
        System.system_time(:millisecond)

    at = at_ms |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601()

    emit(
      state,
      "trace_activated",
      Map.merge(info || %{}, %{
        trace_id: id,
        kind: (trace && trace.kind) || info[:kind],
        key: (trace && trace.key) || info[:key],
        actor: actor,
        job_id: job_id,
        at: at
      })
    )

    {:noreply, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.activation_started", e)
      {:noreply, state}
  end

  def handle_cast({:activation_failed, id, actor, reason, base}, state) do
    Crane.Trace.Animation.drop_activation(id, actor)

    if Allowance.checked?(),
      do:
        Allowance.give_back(:activation, DateTime.utc_now(),
          band: Allowance.band((base || %{})[:s])
        )

    release_unmarked(state, id, actor, "launch_failed", reason)

    emit(
      state,
      "trace_activation_skipped",
      Map.merge(base || %{}, %{trace_id: id, actor: actor, reason: "launch_failed", error: reason})
    )

    {:noreply, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.activation_failed", e)
      {:noreply, state}
  end

  def handle_cast({:activation_concluded, id, actor, job_id, outcome, detail}, state) do
    if outcome == "never_ran",
      do: Crane.Trace.Animation.forget_activation(id, actor),
      else: Crane.Trace.Animation.mark_activation(id, actor, %{ended: true, ending: outcome})

    trace = get(id)

    case {outcome, trace} do
      {"closed", %{} = t} ->
        do_close(state, t, Map.get(detail, :resolution, %{by: actor, job_id: job_id}))

      {"never_ran", %{}} ->
        release_unmarked(state, id, actor, "never_ran", detail[:note])

      {"awaiting_door", %{} = t} ->
        cid = detail[:change_id]
        hours = Map.get(Crane.Evolution.params(), :workshop_decision_hours, 48)
        until = DateTime.add(DateTime.utc_now(), hours * 3600, :second)

        if is_binary(cid),
          do:
            put_hold(
              state,
              t,
              "change:" <> cid,
              until,
              "awaiting the #{detail[:door] || "change"} door"
            )

      {"answered", %{} = t} ->
        mark = %{
          actor: actor,
          at: DateTime.to_iso8601(DateTime.utc_now()),
          outcome: "answered",
          note: detail[:note]
        }

        t = Map.delete(t, :close_request)

        if t.status == "claimed" and t.claimed_by == actor do
          release_with_mark(state, t, mark)
        else
          updated = %{t | attempted: t.attempted ++ [mark]}
          :ets.insert(@table, {id, updated})

          emit(
            state,
            "trace_attempted",
            Map.merge(mark, %{
              id: id,
              kind: t.kind,
              key: t.key,
              attempts: length(updated.attempted)
            })
          )
        end

        send(self(), {:evaluate, id, "answered"})

      {o, %{} = t} when o in ["no_effect", "job_failed", "interrupted"] ->
        mark = %{
          actor: actor,
          at: DateTime.to_iso8601(DateTime.utc_now()),
          outcome: o,
          note: if(o == "interrupted", do: detail[:note])
        }

        t = Map.delete(t, :close_request)

        if t.status == "claimed" and t.claimed_by == actor do
          release_with_mark(state, t, mark)
        else
          updated = %{t | attempted: t.attempted ++ [mark]}
          :ets.insert(@table, {id, updated})

          emit(
            state,
            "trace_attempted",
            Map.merge(mark, %{
              id: id,
              kind: t.kind,
              key: t.key,
              attempts: length(updated.attempted)
            })
          )
        end

        if o != "interrupted", do: do_adapt(state, actor, t.kind, :reopened)
        send(self(), {:evaluate, id, "activation_ended"})

      _ ->
        :ok
    end

    emit(
      state,
      "trace_activation_ended",
      Map.merge(detail || %{}, %{
        trace_id: id,
        kind: trace && trace.kind,
        key: trace && trace.key,
        actor: actor,
        job_id: job_id,
        outcome: outcome
      })
    )

    {:noreply, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.activation_concluded", e)
      {:noreply, state}
  end

  def handle_cast({:workshop_result, id, convener, result, base}, state) do
    case result do
      {:ok, ws} ->
        emit(
          state,
          "trace_workshop_convened",
          Map.merge(base, %{
            trace_id: id,
            convener: convener,
            workshop_id: ws_id(ws),
            by: "runtime",
            at: DateTime.to_iso8601(DateTime.utc_now())
          })
        )

      other ->
        if base[:allowance_taken], do: Allowance.give_back(:workshop)

        reason =
          case other do
            {:error, r} -> r
            r -> r
          end

        activation_skip(
          state,
          Map.merge(base, %{
            trace_id: id,
            actor: convener,
            error: inspect(reason) |> String.slice(0, 200)
          }),
          :convene_failed,
          true
        )
    end

    {:noreply, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.workshop_result", e)
      {:noreply, state}
  end

  def handle_cast({:hold, id, actor, until}, state) do
    case get(id) do
      %{status: "open"} = trace ->
        updated = %{trace | claimed_by: actor, claim_expires_at: DateTime.to_iso8601(until)}
        :ets.insert(@table, {updated.id, updated})

        emit(state, "would_claim_held", %{
          trace_id: id,
          kind: trace.kind,
          key: trace.key,
          actor: actor,
          until: DateTime.to_iso8601(until)
        })

      _ ->
        :ok
    end

    {:noreply, state}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.hold", e)
      {:noreply, state}
  end

  defp do_close(state, trace, resolution) do
    now = DateTime.utc_now()
    :ets.delete(@table, trace.id)
    :ets.delete(@offer_table, trace.id)
    :ets.delete(@discovery_table, trace.id)
    res = Map.new(resolution || %{}, fn {k, v} -> {to_string(k), v} end)

    emit(state, "trace_closed", %{
      id: trace.id,
      kind: trace.kind,
      key: trace.key,
      resolution: res,
      by: res["by"],
      recurrences: trace.recurrences,
      attempts: length(trace.attempted),
      probe: trace.probe,
      open_hours: Float.round(Trace.open_hours(trace, now), 2),
      would_have_activated: trace.claimed_by,
      claimed: Trace.claimed?(trace, now),
      closed_at: DateTime.to_iso8601(now)
    })

    stagnation(state, trace.kind, door_verified?(res))
    :ok
  end

  defp door_verified?(res) do
    case res["verified_by"] || res[:verified_by] do
      "door:" <> _ -> true
      _ -> false
    end
  end

  defp stagnation(state, kind, verified?) do
    window = push_window(kind, verified?)

    if length(window) >= @stagnation_window and not Enum.any?(window) and trails(kind) != %{} do
      reset_trails(kind)

      emit(state, "trail_reset", %{
        kind: kind,
        closes: @stagnation_window,
        reason: "no_verified_close_in_last_#{@stagnation_window}"
      })
    end
  rescue
    e -> Crane.FailSoft.record("trace_router.stagnation", e)
  end

  defp push_window(kind, verified?) do
    prior =
      case :ets.lookup(@trail_table, {:window, kind}) do
        [{_, w}] -> w
        _ -> []
      end

    window = Enum.take([verified? | prior], @stagnation_window)
    :ets.insert(@trail_table, {{:window, kind}, window})
    window
  end

  defp reset_trails(kind) do
    :ets.match_delete(@trail_table, {{kind, :_}, :_})
    :ets.delete(@trail_table, {:window, kind})
  end

  defp credit(state, trace, c, now) do
    actor = c[:actor] || c["actor"]
    weight = c[:weight] || c["weight"]

    if is_binary(actor) and is_number(weight) and weight > 0 do
      a = add_trail(trace.kind, actor, weight)

      emit(state, "trail_credited", %{
        trace_id: trace.id,
        kind: trace.kind,
        actor: actor,
        weight: weight,
        trail: a,
        at: DateTime.to_iso8601(now)
      })

      if weight >= 1, do: do_adapt(state, actor, trace.kind, :clean)
      [actor]
    else
      []
    end
  end

  defp add_trail(kind, actor, weight) do
    a = trail(actor, kind) + weight
    :ets.insert(@trail_table, {{kind, actor}, a})
    a
  end

  defp until_dt(%DateTime{} = dt), do: {:ok, dt}

  defp until_dt(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> {:error, :bad_until}
    end
  end

  defp until_dt(_), do: {:error, :bad_until}

  defp hold_free(trace, holder, now) do
    if Trace.held?(trace, now) and trace.claimed_by != holder,
      do: {:error, {:held, trace.claimed_by}},
      else: :ok
  end

  defp put_hold(state, trace, holder, until, why) do
    replaced =
      if Trace.claimed?(trace) and not Trace.hold_holder?(trace.claimed_by), do: trace.claimed_by

    until_iso = DateTime.to_iso8601(until)

    updated =
      %{
        Map.delete(trace, :close_request)
        | status: "claimed",
          claimed_by: holder,
          claim_expires_at: until_iso
      }
      |> Map.put(:hold, %{holder: holder, why: why, at: DateTime.to_iso8601(DateTime.utc_now())})

    :ets.insert(@table, {trace.id, updated})

    emit(state, "trace_held", %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      holder: holder,
      until: until_iso,
      why: why,
      replaced: replaced
    })

    updated
  end

  defp do_adapt(state, actor, kind, how) do
    current = theta(actor, kind, :interest)
    law = StimulusLaw.new(%{theta: current}) |> StimulusLaw.adapt(how)
    :ets.insert(@theta_table, {{actor, kind}, law.theta})

    emit(state, "theta_adapted", %{
      actor: actor,
      kind: kind,
      how: Atom.to_string(how),
      from: current,
      to: law.theta
    })

    law.theta
  end

  defp release_unmarked(state, id, actor, outcome, note) do
    case get(id) do
      %{status: "claimed", claimed_by: ^actor} = trace ->
        until =
          DateTime.utc_now()
          |> DateTime.add(Trace.params().claim_ttl_seconds, :second)
          |> DateTime.to_iso8601()

        :ets.insert(
          @table,
          {id,
           %{
             Map.delete(trace, :close_request)
             | status: "open",
               claimed_by: actor,
               claim_expires_at: until
           }}
        )

        emit(state, "trace_claim_released", %{
          trace_id: id,
          kind: trace.kind,
          key: trace.key,
          actor: actor,
          outcome: outcome,
          note: note
        })

        emit(state, "would_claim_held", %{
          trace_id: id,
          kind: trace.kind,
          key: trace.key,
          actor: actor,
          until: until
        })

      _ ->
        :ok
    end
  end

  defp release_with_mark(state, trace, mark) do
    updated = %{
      Map.delete(trace, :close_request)
      | attempted: trace.attempted ++ [mark],
        status: "open",
        claimed_by: nil,
        claim_expires_at: nil
    }

    :ets.insert(@table, {updated.id, updated})

    emit(state, "trace_claim_released", %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      actor: mark.actor,
      outcome: mark.outcome,
      note: mark[:note],
      found_nothing: mark[:found_nothing]
    })

    emit(
      state,
      "trace_attempted",
      Map.merge(mark, %{
        id: trace.id,
        kind: trace.kind,
        key: trace.key,
        attempts: length(updated.attempted)
      })
    )

    updated
  end

  defp do_claim(state, trace, actor, job_id, note, now, ttl \\ nil) do
    ttl = ttl || Trace.params().claim_ttl_seconds
    expires = now |> DateTime.add(ttl, :second) |> DateTime.to_iso8601()
    updated = %{trace | status: "claimed", claimed_by: actor, claim_expires_at: expires}
    :ets.insert(@table, {updated.id, updated})

    emit(state, "trace_claimed", %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      actor: actor,
      job_id: job_id,
      note: note,
      s: Trace.stimulus(trace, now),
      recurrences: trace.recurrences,
      expires_at: expires,
      took_over_would_claim: trace.claimed_by,
      claimed_at: DateTime.to_iso8601(now)
    })

    {:ok, updated}
  end

  defp evaluate_and_record(state, trace, occasion) do
    if Trace.claimed?(trace), do: :claimed, else: evaluate_open(state, trace, occasion)
  rescue
    e ->
      Crane.FailSoft.record("trace_router.evaluate", e)
      :failed
  end

  defp evaluate_open(state, trace, occasion) do
    eval_opts = state.evaluate_opts || Application.get_env(:crane, :trace_evaluate_opts, [])

    eval_opts =
      eval_opts
      |> Keyword.put_new(:theta_fn, &theta/3)
      |> Keyword.update(
        :discovery_fn,
        cached_discovery(trace, occasion, &Activation.default_discovery/1),
        &cached_discovery(trace, occasion, &1)
      )

    offer = Activation.evaluate(trace, eval_opts)
    print = Activation.fingerprint(offer)

    last =
      case :ets.lookup(@offer_table, trace.id) do
        [{_, v}] -> v
        _ -> nil
      end

    offered? =
      if last != print do
        :ets.insert(@offer_table, {trace.id, print})

        emit(
          state,
          "activation_offered",
          Map.merge(offer, %{
            occasion: occasion,
            recurrences: trace.recurrences,
            waiting_on: length(trace.waiting_on),
            mode: to_string(Trace.mode())
          })
        )

        true
      else
        false
      end

    standing? = is_binary(offer.chosen) and claim_standing?(trace, offer.chosen)
    top = if offer.chosen == nil, do: top_of_gradient(state, trace, offer, occasion)

    cond do
      is_binary(offer.chosen) and not standing? ->
        updated = record_would_activate(state, trace, offer, occasion)

        cond do
          animate?(updated, offer) ->
            start_animation(state, updated, offer, occasion)

          activate?(updated, offer) and offer.chosen_tier == :closer and
              not Trace.convenes?(updated.kind) ->
            activation_skip(
              state,
              %{
                trace_id: updated.id,
                kind: updated.kind,
                key: updated.key,
                actor: offer.chosen,
                tier: :closer,
                s: offer.s,
                occasion: occasion,
                frame: "closer",
                mode: to_string(Crane.Evolution.mode())
              },
              :single_actor_kind,
              true
            )

          activate?(updated, offer) ->
            start_activation(state, updated, offer, occasion)

          true ->
            :would_activate
        end

      top != nil ->
        top

      occasion == "recurrence" and standing? and animate?(trace, offer) ->
        start_animation(state, trace, offer, occasion)

      offered? ->
        :recorded

      true ->
        :unchanged
    end
  end

  defp cached_discovery(trace, occasion, discovery_fn) do
    fn text ->
      ttl_s = Trace.params().discovery_ttl_hours * 3600
      now = System.system_time(:second)

      cached =
        case :ets.lookup(@discovery_table, trace.id) do
          [{_, {verdict, at}}] when occasion == "tick" and now - at < ttl_s -> {:hit, verdict}
          _ -> :miss
        end

      case cached do
        {:hit, verdict} ->
          verdict

        :miss ->
          verdict = discovery_fn.(text)
          :ets.insert(@discovery_table, {trace.id, {verdict, now}})
          verdict
      end
    end
  end

  def discovery_cached(trace_id) do
    case :ets.lookup(@discovery_table, trace_id) do
      [{_, v}] -> v
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp animate?(trace, offer) do
    trace.kind == "gap:need" and trace.recurrences >= 1 and Trace.triage_animation() == :enact and
      offer.chosen == Crane.Governance.SpawnProposal.Triage.actor()
  end

  defp start_animation(state, trace, offer, occasion) do
    opts = state.animation_opts || Application.get_env(:crane, :trace_animation_opts, [])
    emitter = fn type, payload -> emit(state, type, payload) end
    runner = Keyword.get(opts, :runner, &Task.start/1)

    runner.(fn ->
      Crane.Trace.Animation.triage(
        trace,
        offer,
        Keyword.merge(opts, emit: emitter, occasion: occasion)
      )
    end)

    :animating
  rescue
    e ->
      Crane.FailSoft.record("trace_router.start_animation", e)
      :would_activate
  end

  defp activate?(trace, offer) do
    is_binary(offer.chosen) and trace.probe != true and Trace.activation_enacted?(trace.kind) and
      (s3_core?(trace, offer) or Crane.Evolution.enacting?())
  end

  defp s3_core?(trace, offer),
    do: trace.kind == "systemic_failure" and offer.chosen_tier in [:addressed, :interest]

  defp start_activation(state, trace, offer, occasion) do
    now = DateTime.utc_now()
    p = Trace.params()
    actor = offer.chosen
    opts = state.animation_opts || Application.get_env(:crane, :trace_animation_opts, [])

    triage_running =
      length(
        Keyword.get(opts, :running_fn, &Crane.Governance.SpawnProposal.Triage.running_keys/0).()
      )

    running = triage_running + Animation.activations_running(now)
    launched = Animation.recent_launches(now)

    base = %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      actor: actor,
      tier: offer.chosen_tier,
      s: offer.s,
      theta: offer.candidates |> Enum.find(&(&1.actor == actor)) |> then(&(&1 && &1.theta)),
      occasion: occasion,
      frame: "activation",
      cap_per_hour: p.animation_cap_per_hour,
      launched_last_hour: launched,
      max_running: p.animation_max_running,
      running: running,
      mode: "enact"
    }

    cond do
      offer.chosen_tier not in Trace.enacted_tiers() ->
        activation_skip(state, base, :not_enacted_tier, true)

      (own = Animation.activated_recently(trace.id, actor, now)) != nil ->
        activation_skip(
          state,
          Map.put(base, :own_launch, Map.take(own, [:job_id, :at_ms, :ending])),
          :activated_recently,
          true
        )

      launched >= p.animation_cap_per_hour ->
        activation_skip(state, base, :cap_per_hour, false)

      running >= p.animation_max_running ->
        activation_skip(state, base, :max_running, false)

      allowance_refused?(state, base, :activation, now) ->
        :would_activate

      true ->
        {:ok, claimed} =
          do_claim(state, trace, actor, nil, "activation", now, p.activation_claim_ttl_seconds)

        Animation.note_activation(trace.id, actor, %{
          at_ms: DateTime.to_unix(now, :millisecond),
          kind: trace.kind,
          key: trace.key
        })

        runner = Keyword.get(opts, :runner, &Task.start/1)
        server = self()

        act_opts =
          Keyword.merge(opts,
            server: server,
            occasion: occasion,
            max_steps: frame_steps(trace.kind),
            tier: offer.chosen_tier,
            row_fields: Map.merge(base, %{launched_last_hour: launched + 1, running: running + 1})
          )

        runner.(fn -> Animation.activate(claimed, offer, act_opts) end)
        :activating
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.start_activation", e)
      :would_activate
  end

  defp activation_skip(state, base, reason, once?) do
    unless once? and Crane.Trace.Animation.skip_noted?(base.trace_id, base.actor, reason) do
      emit(state, "trace_activation_skipped", Map.put(base, :reason, Atom.to_string(reason)))
    end

    :would_activate
  end

  defp allowance_refused?(state, base, kind, now) do
    taken =
      if Allowance.checked?(),
        do: Allowance.take(kind, now, band: if(kind == :activation, do: Allowance.band(base[:s])))

    cond do
      taken in [nil, :ok] ->
        false

      true ->
        enforced = Allowance.enforced?()

        reason =
          if taken == {:error, :closer_share}, do: "allowance_closer_share", else: "allowance"

        unless Allowance.skip_noted?(base.trace_id, now) do
          emit(
            state,
            "trace_activation_skipped",
            Map.merge(base, %{
              reason: reason,
              allowance: Allowance.status(now),
              enforced: enforced,
              what: to_string(kind)
            })
          )
        end

        enforced
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.allowance", e)
      false
  end

  defp start_convene(state, trace, offer, occasion, convener) do
    now = DateTime.utc_now()
    opts = state.animation_opts || Application.get_env(:crane, :trace_animation_opts, [])

    base = %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      actor: convener,
      tier: :closer,
      s: offer.s,
      occasion: occasion,
      frame: "workshop",
      mode: to_string(Crane.Evolution.mode())
    }

    cond do
      not Trace.convenes?(trace.kind) ->
        activation_skip(state, base, :single_actor_kind, true)

      not Crane.Evolution.enacting?() ->
        :would_activate

      convened_recently?(trace.id, now) ->
        :would_activate

      allowance_refused?(state, base, :workshop, now) ->
        :would_activate

      true ->
        :ets.insert(@trail_table, {{:convened, trace.id}, DateTime.to_unix(now)})
        convene_fn = Keyword.get(opts, :convene_fn, &Crane.Workshop.convene/3)
        runner = Keyword.get(opts, :runner, &Task.start/1)
        server = self()
        row = Map.put(base, :allowance_taken, Allowance.checked?())

        runner.(fn ->
          result =
            try do
              convene_fn.(trace.id, convener, by: :runtime)
            rescue
              e -> {:error, {:raised, Exception.message(e)}}
            catch
              kind, reason -> {:error, {kind, reason}}
            end

          GenServer.cast(server, {:workshop_result, trace.id, convener, result, row})
        end)

        :convening
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.start_convene", e)
      :would_activate
  end

  defp convened_recently?(trace_id, now) do
    case :ets.lookup(@trail_table, {:convened, trace_id}) do
      [{_, at}] -> DateTime.to_unix(now) - at < @convene_window_s
      _ -> false
    end
  end

  defp top_of_gradient(state, trace, offer, occasion) do
    cond do
      trace.probe == true or Trace.claimed?(trace) or not Crane.Evolution.active?() ->
        nil

      Trace.fires?(offer.s, Trace.theta_seed(:closer)) and Trace.convenes?(trace.kind) and
        Trace.activation_enacted?(trace.kind) and Crane.Evolution.enacting?() and
          not convened_recently?(trace.id, DateTime.utc_now()) ->
        start_convene(state, trace, offer, occasion, nil)

      Trace.fires?(offer.s, Trace.theta_seed(:orchestrator)) ->
        start_staffing(state, trace, offer)

      true ->
        nil
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_router.top_of_gradient", e)
      nil
  end

  defp start_staffing(state, trace, offer) do
    if Staffing.reserve(trace.id) do
      opts = state.animation_opts || Application.get_env(:crane, :trace_animation_opts, [])
      runner = Keyword.get(opts, :runner, &Task.start/1)
      emitter = fn type, payload -> emit(state, type, payload) end

      staffing_opts =
        Keyword.merge(Keyword.get(opts, :staffing_opts, []), offer: offer, emit: emitter)

      runner.(fn -> Staffing.respond(trace, staffing_opts) end)
      :orphaned
    end
  end

  defp claim_standing?(%{claimed_by: actor, claim_expires_at: exp}, actor) when is_binary(exp) do
    case DateTime.from_iso8601(exp) do
      {:ok, dt, _} -> DateTime.compare(dt, DateTime.utc_now()) == :gt
      _ -> false
    end
  end

  defp claim_standing?(_trace, _actor), do: false

  defp record_would_activate(state, trace, offer, occasion) do
    now = DateTime.utc_now()
    ttl = Trace.params().claim_ttl_seconds
    expires = now |> DateTime.add(ttl, :second) |> DateTime.to_iso8601()
    updated = %{trace | claimed_by: offer.chosen, claim_expires_at: expires}
    :ets.insert(@table, {updated.id, updated})

    emit(state, "would_activate", %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      actor: offer.chosen,
      tier: offer.chosen_tier,
      s: offer.s,
      theta:
        offer.candidates |> Enum.find(&(&1.actor == offer.chosen)) |> then(&(&1 && &1.theta)),
      occasion: occasion,
      expires_at: expires,
      max_steps: Map.get(@frame_steps, trace.kind, @default_frame_steps),
      goal: trace.text,
      mode: to_string(Trace.mode()),
      enact_arm: enact_arm(trace, offer)
    })

    updated
  end

  defp enact_arm(%{kind: "gap:need"} = trace, offer) do
    cond do
      offer.chosen != Crane.Governance.SpawnProposal.Triage.actor() ->
        "S3: one LlmReact job under the actor's identity on the activation profile; nothing enqueued in #{Trace.mode()}"

      trace.recurrences < 1 ->
        "single occasion — the hourly tick's door; the trace path animates triage on a recurrence (#{Trace.triage_animation()})"

      true ->
        "one bounded triage job for this need through Triage.launch/2 — #{Trace.triage_animation()}"
    end
  end

  defp enact_arm(trace, offer) do
    cond do
      not Trace.activation_enacted?(trace.kind) ->
        "S3: one LlmReact job under the actor's identity on the activation profile; kind #{trace.kind} not in trace_activation_kinds — nothing enqueued"

      offer.chosen_tier == :closer and not Trace.convenes?(trace.kind) ->
        "a #{trace.kind} need is its own actor's; the closer is not asked — nothing enqueued"

      offer.chosen_tier == :closer ->
        "the closer decides, routes or raises alone first — one LlmReact job, frame closer " <>
          "(evolution #{Crane.Evolution.mode()}); a workshop is convened once the closer has tried, or by its own call"

      offer.chosen_tier not in Trace.enacted_tiers() ->
        "S3: a #{offer.chosen_tier}-tier choice stays rows-only in S3 (a search guess does not animate a job yet) — nothing enqueued"

      true ->
        "S3: one LlmReact job under the actor's identity on the activation profile — enacted (claim, then enqueue, within the shared caps)"
    end
  end

  defp expire_claims(state, now) do
    list_open()
    |> Enum.filter(fn t ->
      is_binary(t.claim_expires_at) and not claim_standing?(t, t.claimed_by)
    end)
    |> Enum.map(fn t ->
      updated = %{t | status: "open", claimed_by: nil, claim_expires_at: nil}
      :ets.insert(@table, {t.id, updated})
      type = if t.status == "claimed", do: "trace_claim_expired", else: "would_claim_expired"

      emit(state, type, %{
        trace_id: t.id,
        kind: t.kind,
        key: t.key,
        actor: t.claimed_by,
        expired_at: DateTime.to_iso8601(now)
      })

      :ok
    end)
    |> length()
  end

  defp replay do
    events = Crane.EventLog.recent(Trace.stream(), @replay_limit)

    events |> Enum.reverse() |> fold_rows()

    {:ets.info(@table, :size), length(events)}
  rescue
    e ->
      Crane.FailSoft.record("trace_router.replay", e)
      {0, 0}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_router.replay", {:exit, reason})
      {0, 0}
  end

  defp fold("trace_opened", p) do
    with id when is_binary(id) <- p["id"],
         kind when is_binary(kind) <- p["kind"],
         key when is_binary(key) <- p["key"] do
      :ets.insert(
        @table,
        {id,
         %{
           id: id,
           kind: kind,
           key: key,
           text: p["text"],
           plane: p["plane"],
           lineage_root: p["lineage_root"],
           conversation_id: p["conversation_id"],
           written_by: p["written_by"],
           detected_by: List.wrap(p["detected_by"]),
           candidates: List.wrap(p["candidates"]),
           waiting_on: List.wrap(p["waiting_on"]),
           recurrences: p["recurrences"] || 0,
           attempted: List.wrap(p["attempted"]),
           status: "open",
           resolution: nil,
           probe: p["probe"] == true,
           source: p["source"] || %{},
           opened_at: p["opened_at"],
           closed_at: nil,
           claimed_by: nil,
           claim_expires_at: nil,
           origin:
             if(p["origin"] in Trace.origins(), do: p["origin"], else: Trace.legacy_origin(p))
         }}
      )
    end
  end

  defp fold("trace_recurred", p) do
    update(p["id"], fn t ->
      %{
        t
        | recurrences: p["recurrences"] || t.recurrences + 1,
          waiting_on: List.wrap(p["waiting_on"])
      }
    end)
  end

  defp fold("trace_released", p),
    do: update(p["id"], fn t -> %{t | waiting_on: List.wrap(p["remaining"])} end)

  defp fold("trace_attempted", p) do
    mark = %{actor: p["actor"], at: p["at"], outcome: p["outcome"]}
    mark = if p["note"], do: Map.put(mark, :note, p["note"]), else: mark
    mark = if p["found_nothing"] == true, do: Map.put(mark, :found_nothing, true), else: mark
    update(p["id"], fn t -> %{t | attempted: t.attempted ++ [mark]} end)
  end

  defp fold("trace_passed_on", p) do
    update(p["trace_id"], fn t ->
      %{t | candidates: Enum.uniq(t.candidates ++ List.wrap(p["to"]))}
    end)
  end

  defp fold("trace_close_requested", p) do
    req = %{
      actor: p["actor"],
      job_id: p["job_id"],
      resolution: p["resolution"],
      evidence: p["evidence"],
      at: p["at"]
    }

    update(p["trace_id"], fn t -> Map.put(t, :close_request, req) end)
  end

  defp fold("trace_activated", p) do
    with id when is_binary(id) <- p["trace_id"], actor when is_binary(actor) <- p["actor"] do
      at_ms =
        case p["at"] && DateTime.from_iso8601(p["at"]) do
          {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
          _ -> System.system_time(:millisecond)
        end

      Crane.Trace.Animation.note_activation(id, actor, %{
        at_ms: at_ms,
        job_id: p["job_id"],
        kind: p["kind"],
        key: p["key"]
      })

      Allowance.note(:activation, p["at"], band: Allowance.band(p["s"]))
    end
  end

  defp fold("trace_activation_ended", p) do
    cond do
      not (is_binary(p["trace_id"]) and is_binary(p["actor"])) ->
        :ok

      p["outcome"] == "never_ran" ->
        Crane.Trace.Animation.forget_activation(p["trace_id"], p["actor"])

      true ->
        Crane.Trace.Animation.mark_activation(p["trace_id"], p["actor"], %{
          ended: true,
          ending: p["outcome"]
        })
    end
  end

  defp fold("trace_closed", p) do
    if is_binary(p["id"]), do: :ets.delete(@table, p["id"])
    if is_binary(p["kind"]), do: push_window(p["kind"], door_verified?(p["resolution"] || %{}))
  end

  defp fold("trace_boosted", p) do
    update(p["trace_id"], fn t ->
      entry = %{at: p["at"], deltas: p["deltas"], by: p["by"]}

      t
      |> Map.put(:recurrences, p["recurrences"] || t.recurrences + (p["deltas"] || 0))
      |> Map.put(:boosts, Enum.take(Map.get(t, :boosts, []) ++ [entry], -@boosts_kept))
    end)
  end

  defp fold("trace_held", p) do
    update(p["trace_id"], fn t ->
      %{
        Map.delete(t, :close_request)
        | status: "claimed",
          claimed_by: p["holder"],
          claim_expires_at: p["until"]
      }
      |> Map.put(:hold, %{holder: p["holder"], why: p["why"]})
    end)
  end

  defp fold("trace_hold_released", p) do
    update(p["trace_id"], fn t ->
      if t.claimed_by == p["holder"],
        do: %{
          Map.drop(t, [:close_request, :hold])
          | status: "open",
            claimed_by: nil,
            claim_expires_at: nil
        },
        else: t
    end)
  end

  defp fold("trail_credited", p) do
    if is_binary(p["kind"]) and is_binary(p["actor"]) and is_number(p["weight"]) do
      add_trail(p["kind"], p["actor"], p["weight"])
      if is_binary(p["trace_id"]), do: Allowance.earn(p["trace_id"], p["at"])
    end
  end

  defp fold("trail_reset", p), do: if(is_binary(p["kind"]), do: reset_trails(p["kind"]))

  defp fold("trace_workshop_convened", p) do
    if is_binary(p["trace_id"]) do
      at =
        case p["at"] && DateTime.from_iso8601(p["at"]) do
          {:ok, dt, _} -> dt
          _ -> DateTime.utc_now()
        end

      :ets.insert(@trail_table, {{:convened, p["trace_id"]}, DateTime.to_unix(at)})
      Allowance.note(:workshop, p["at"])
    end
  end

  defp fold("trace_orphaned", p) do
    if p["reason"] == Staffing.reason() and is_binary(p["trace_id"]),
      do: Staffing.note(p["trace_id"], p["at"])
  end

  defp fold("trace_claimed", p) do
    update(p["trace_id"], fn t ->
      %{t | status: "claimed", claimed_by: p["actor"], claim_expires_at: p["expires_at"]}
    end)
  end

  defp fold(type, p) when type in ["trace_claim_released", "trace_claim_expired"] do
    update(p["trace_id"], fn t ->
      %{Map.delete(t, :close_request) | status: "open", claimed_by: nil, claim_expires_at: nil}
    end)
  end

  defp fold("would_claim_held", p) do
    update(p["trace_id"], fn t ->
      if(t.status == "claimed",
        do: t,
        else: %{t | claimed_by: p["actor"], claim_expires_at: p["until"]}
      )
    end)
  end

  defp fold("theta_adapted", p) do
    if is_binary(p["actor"]) and is_binary(p["kind"]) and is_number(p["to"]),
      do: :ets.insert(@theta_table, {{p["actor"], p["kind"]}, p["to"] * 1.0})
  end

  defp fold(_type, _p), do: :ok

  defp update(id, fun) when is_binary(id) do
    case :ets.lookup(@table, id) do
      [{_, t}] -> :ets.insert(@table, {id, fun.(t)})
      _ -> :ok
    end
  end

  defp update(_, _), do: :ok

  defp emit(state, type, payload) do
    emitter =
      state.emitter || Application.get_env(:crane, :trace_emitter, &Crane.EventLog.append/3)

    emitter.(Trace.stream(), type, Crane.JsonSafe.sanitize(payload))
    :ok
  rescue
    e ->
      Logger.warning("[trace_router] #{type} record failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, reason ->
      Logger.warning("[trace_router] #{type} record failed: #{inspect(reason)}")
      :ok
  end
end
