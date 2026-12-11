# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.AuditGate do
  @moduledoc """
  Audit gate that decides whether job admission proceeds while an audit is in force. Admission
  checks read an ETS table so they stay cheap, and they fail open to :admit if the table or
  the server is unavailable. While an audit is active, in enforce mode, requests that are not
  exempt by channel or descriptor are held; in observe mode they are admitted and a would_hold
  event is appended to the event log. The module also tracks held correlation roots and audit
  expiry, and it rebuilds its state from the event stream on startup.
  - start_audit/2, renew_audit/2, extend_audit/3 and clear_audit/1 manage the audit window and
    its expiry.
  - check_admission/3 and admit_or_hold/6 decide admission for a job.
  - hold_correlations/3 and release_correlations/1 hold and release correlation roots.
  - set_mode/1 switches between :observe and :enforce.
  - guard_ttl_ms/1 derives a window from override_guard and kill_guard identifiers.
  """

  use GenServer

  use Crane.Introspectable,
    name: "audit_gate",
    summary: "audited-authority gate: holds in force and their scopes",
    via: :status

  require Logger

  alias Crane.EventLog

  @stream "audit:gate"
  @gate_table :audit_gate_active
  @replay_limit 500

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec check_admission(String.t() | nil, String.t() | nil, map()) :: :admit | :maybe_hold
  def check_admission(channel, correlation_root \\ nil, descriptor \\ %{}) do
    if cascade_match?(correlation_root) and not exempt?(channel, descriptor) do
      :maybe_hold
    else
      case :ets.lookup(@gate_table, :active) do
        [{:active, _}] = armed ->
          if expired_in_table?(),
            do: :admit,
            else: armed_admission(armed, channel, correlation_root, descriptor)

        [] ->
          :admit
      end
    end
  rescue
    _ -> :admit
  end

  defp expired_in_table? do
    case :ets.lookup(@gate_table, :expires_at) do
      [{:expires_at, ms}] when is_integer(ms) -> System.system_time(:millisecond) >= ms
      _ -> false
    end
  end

  defp armed_admission(armed, channel, correlation_root, descriptor) do
    case armed do
      [{:active, :enforce}] ->
        if exempt?(channel, descriptor), do: :admit, else: :maybe_hold

      [{:active, :observe}] ->
        unless exempt?(channel, descriptor) do
          EventLog.append(@stream, "would_hold", %{
            channel: channel,
            correlation_root: correlation_root,
            delegation_depth:
              Map.get(descriptor, :delegation_depth) || Map.get(descriptor, "delegation_depth")
          })
        end

        :admit
    end
  end

  defp cascade_match?(correlation_root) when is_binary(correlation_root) do
    case :ets.lookup(@gate_table, :cascade) do
      [{:cascade, roots}] -> MapSet.member?(roots, correlation_root)
      _ -> false
    end
  rescue
    _ -> false
  end

  defp cascade_match?(_), do: false

  @spec admit_or_hold(
          String.t(),
          String.t() | nil,
          String.t() | nil,
          (-> :ok | {:error, term()}),
          map() | nil,
          map()
        ) :: :ok | :held | {:error, term()}
  def admit_or_hold(
        job_id,
        channel,
        correlation_root,
        dispatch_fun,
        intent \\ nil,
        descriptor \\ %{}
      )
      when is_function(dispatch_fun, 0) do
    GenServer.call(
      __MODULE__,
      {:admit_or_hold, job_id, channel, correlation_root, dispatch_fun, intent, descriptor}
    )
  catch
    :exit, _ -> dispatch_fun.()
  end

  @spec hold_correlations(String.t(), [String.t()], keyword()) :: :ok | {:error, :no_roots}
  def hold_correlations(started_by, roots, _opts \\ []) when is_list(roots) do
    case Enum.filter(roots, &is_binary/1) do
      [] -> {:error, :no_roots}
      roots -> GenServer.call(__MODULE__, {:hold_correlations, started_by, roots})
    end
  end

  @spec release_correlations(String.t()) ::
          {:ok, %{released: non_neg_integer(), failed: non_neg_integer()}} | {:error, :not_active}
  def release_correlations(cleared_by) do
    GenServer.call(__MODULE__, {:release_correlations, cleared_by})
  end

  @spec start_audit(String.t(), keyword()) :: :ok
  def start_audit(started_by, opts \\ []) do
    GenServer.call(__MODULE__, {:start_audit, started_by, opts})
  end

  @spec renew_audit(String.t(), pos_integer()) :: :ok | :not_active
  def renew_audit(renewed_by, ttl_ms) when is_integer(ttl_ms) and ttl_ms > 0 do
    GenServer.call(__MODULE__, {:renew_audit, renewed_by, ttl_ms})
  catch
    :exit, _ -> :not_active
  end

  def renew_audit(_, _), do: :not_active

  @spec extend_audit(String.t(), pos_integer() | :indefinite, String.t()) ::
          {:ok, %{expires_at: DateTime.t() | nil}}
          | {:error, :not_active | :reason_required | :bad_duration}
  def extend_audit(extended_by, duration, reason) do
    cond do
      not (is_binary(reason) and String.trim(reason) != "") ->
        {:error, :reason_required}

      not (duration == :indefinite or (is_integer(duration) and duration > 0)) ->
        {:error, :bad_duration}

      true ->
        GenServer.call(__MODULE__, {:extend_audit, extended_by, duration, reason})
    end
  end

  @spec guard_ttl_ms(String.t() | nil) :: pos_integer() | nil
  def guard_ttl_ms("override_guard:" <> rule),
    do: Crane.Governance.OverrideGuard.rule_window_ms(rule)

  def guard_ttl_ms("kill_guard:" <> rule), do: Crane.KillGuard.rule_window_ms(rule)
  def guard_ttl_ms(_), do: nil

  @spec clear_audit(String.t()) :: {:ok, %{released: non_neg_integer()}} | {:error, :not_active}
  def clear_audit(cleared_by) do
    GenServer.call(__MODULE__, {:clear_audit, cleared_by})
  end

  def status, do: GenServer.call(__MODULE__, :status)

  def set_mode(mode) when mode in [:observe, :enforce] do
    GenServer.call(__MODULE__, {:set_mode, mode})
  end

  @spec global_hold_retired?() :: boolean()
  def global_hold_retired? do
    env = Application.get_env(:crane, :audit_gate, [])
    env = if is_list(env), do: env, else: []
    Keyword.get(env, :global_hold, :retired) != :allowed
  end

  def reset, do: GenServer.call(__MODULE__, :reset)

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @gate_table)
    :ets.new(table, [:named_table, :protected, :set, read_concurrency: true])

    env = Application.get_env(:crane, :audit_gate, [])
    config_mode = retired_mode(Keyword.get(env, :mode, :observe), "config :audit_gate mode")

    deps = %{
      table: table,
      emitter: Keyword.get(opts, :emitter, &EventLog.append/3),
      replay: Keyword.get(opts, :replay, &EventLog.recent/2),
      resolver: Keyword.get(opts, :resolver, &Crane.JobQueue.resolve_held_intent/1),
      on_cascade_cleared:
        Keyword.get(opts, :on_cascade_cleared, &__MODULE__.notify_cascade_cleared/1)
    }

    state = Map.merge(fresh_state(config_mode), deps)

    {:ok, rehydrate(state, config_mode)}
  end

  defp fresh_state(mode) do
    %{
      mode: mode,
      active: false,
      started_by: nil,
      started_at: nil,
      scope: nil,
      held: [],
      cascade: nil,
      cascade_held: [],
      recovered: false,
      expires_at: nil,
      expiry_ref: nil
    }
  end

  @impl true
  def handle_call(
        {:admit_or_hold, job_id, channel, root, dispatch_fun, intent, descriptor},
        _from,
        state
      ) do
    cascade_applies? =
      state.cascade != nil and is_binary(root) and MapSet.member?(state.cascade.roots, root) and
        not exempt?(channel, descriptor)

    cond do
      cascade_applies? ->
        entry = held_entry(state, job_id, channel, dispatch_fun, intent, "cascade", root)
        {:reply, :held, %{state | cascade_held: [entry | state.cascade_held]}}

      not state.active ->
        {:reply, dispatch_fun.(), state}

      is_struct(state.expires_at, DateTime) and
          DateTime.compare(DateTime.utc_now(), state.expires_at) != :lt ->
        {:reply, dispatch_fun.(), state}

      exempt?(channel, descriptor) ->
        {:reply, dispatch_fun.(), state}

      state.mode != :enforce ->
        {:reply, dispatch_fun.(), state}

      true ->
        entry = held_entry(state, job_id, channel, dispatch_fun, intent, "audit", root)
        {:reply, :held, %{state | held: [entry | state.held]}}
    end
  end

  def handle_call({:hold_correlations, started_by, roots}, _from, state) do
    merged =
      case state.cascade do
        nil ->
          %{roots: MapSet.new(roots), started_by: started_by, started_at: DateTime.utc_now()}

        cascade ->
          %{cascade | roots: MapSet.union(cascade.roots, MapSet.new(roots))}
      end

    :ets.insert(state.table, {:cascade, merged.roots})

    emit(state, "cascade_hold_started", %{
      started_by: started_by,
      roots: MapSet.to_list(merged.roots)
    })

    Logger.warning(
      "[audit_gate] cascade hold armed by #{started_by} — deferring new spawns for roots " <>
        "#{inspect(MapSet.to_list(merged.roots))} (running jobs untouched; release via " <>
        "release_correlations/1)"
    )

    {:reply, :ok, %{state | cascade: merged}}
  end

  def handle_call({:release_correlations, cleared_by}, _from, state) do
    if state.cascade do
      held = Enum.reverse(state.cascade_held)
      failed = Enum.count(held, fn entry -> flush_one(state, entry) != :ok end)
      roots = MapSet.to_list(state.cascade.roots)

      :ets.delete(state.table, :cascade)

      emit(state, "cascade_hold_cleared", %{
        cleared_by: cleared_by,
        held_count: length(held),
        failed_count: failed,
        roots: roots
      })

      notify_cleared(state, %{
        "cleared_by" => cleared_by,
        "roots" => roots,
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      })

      Logger.warning(
        "[audit_gate] cascade hold cleared by #{cleared_by} " <>
          "(#{length(held)} held job(s) released, #{failed} failed)"
      )

      {:reply, {:ok, %{released: length(held), failed: failed}},
       %{state | cascade: nil, cascade_held: []}}
    else
      {:reply, {:error, :not_active}, state}
    end
  end

  @impl true
  def handle_call({:start_audit, started_by, opts}, _from, state) do
    scope = Keyword.get(opts, :scope, :all)
    now = DateTime.utc_now()

    ttl_ms =
      case Keyword.get(opts, :ttl_ms) do
        n when is_integer(n) and n > 0 -> n
        _ -> nil
      end

    expires_at = combined_expiry(state, now, ttl_ms && DateTime.add(now, ttl_ms, :millisecond))

    ets_value = if state.mode == :enforce, do: :enforce, else: :observe
    :ets.insert(state.table, {:active, ets_value})

    emit(state, "audit_started", %{
      started_by: started_by,
      scope: scope,
      mode: state.mode,
      ttl_ms: ttl_ms,
      expires_at: expires_at && DateTime.to_iso8601(expires_at)
    })

    Logger.warning(
      "[audit_gate] audit started by #{started_by} (mode=#{state.mode}, scope=#{inspect(scope)}, " <>
        "expires=#{if expires_at, do: DateTime.to_iso8601(expires_at), else: "never (until cleared)"})"
    )

    {:reply, :ok,
     schedule_expiry(%{
       state
       | active: true,
         started_by: started_by,
         started_at: now,
         scope: scope,
         recovered: false,
         expires_at: expires_at
     })}
  end

  @impl true
  def handle_call({:renew_audit, renewed_by, ttl_ms}, _from, state) do
    now = DateTime.utc_now()

    cond do
      not state.active ->
        {:reply, :not_active, state}

      state.expires_at == nil ->
        {:reply, :ok, state}

      true ->
        proposed = DateTime.add(now, ttl_ms, :millisecond)

        if DateTime.compare(proposed, state.expires_at) == :gt do
          emit(state, "audit_renewed", %{
            renewed_by: renewed_by,
            ttl_ms: ttl_ms,
            from: DateTime.to_iso8601(state.expires_at),
            expires_at: DateTime.to_iso8601(proposed)
          })

          {:reply, :ok, schedule_expiry(%{state | expires_at: proposed})}
        else
          {:reply, :ok, state}
        end
    end
  end

  @impl true
  def handle_call({:extend_audit, extended_by, duration, reason}, _from, state) do
    if state.active do
      expires_at =
        if duration == :indefinite,
          do: nil,
          else: DateTime.add(DateTime.utc_now(), duration, :millisecond)

      emit(state, "audit_extended", %{
        extended_by: extended_by,
        started_by: state.started_by,
        reason: reason,
        ttl_ms: if(duration == :indefinite, do: nil, else: duration),
        expires_at: expires_at && DateTime.to_iso8601(expires_at)
      })

      Logger.warning(
        "[audit_gate] audit extended by #{extended_by} to " <>
          "#{if expires_at, do: DateTime.to_iso8601(expires_at), else: "indefinite"}: #{reason}"
      )

      {:reply, {:ok, %{expires_at: expires_at}},
       schedule_expiry(%{state | expires_at: expires_at})}
    else
      {:reply, {:error, :not_active}, state}
    end
  end

  @impl true
  def handle_call({:clear_audit, cleared_by}, _from, state) do
    if state.active do
      {result, state} = do_clear(state, cleared_by, %{})
      {:reply, {:ok, result}, state}
    else
      {:reply, {:error, :not_active}, state}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    reply = %{
      mode: state.mode,
      active: state.active,
      started_by: state.started_by,
      started_at: state.started_at,
      scope: state.scope,
      held_count: length(state.held),
      held_job_ids: state.held |> Enum.reverse() |> Enum.map(& &1.job_id),
      recovered: state.recovered,
      age_seconds: age_seconds(state.started_at),
      expires_at: state.expires_at,
      expires_in_seconds:
        state.expires_at && max(DateTime.diff(state.expires_at, DateTime.utc_now()), 0),
      unrecoverable_count: Enum.count(state.held, &is_nil(&1.intent)),
      cascade_active: state.cascade != nil,
      cascade_roots: if(state.cascade, do: MapSet.to_list(state.cascade.roots), else: []),
      cascade_started_by: state.cascade && state.cascade.started_by,
      cascade_held_count: length(state.cascade_held),
      cascade_held_job_ids: state.cascade_held |> Enum.reverse() |> Enum.map(& &1.job_id)
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_call({:set_mode, :enforce}, _from, state) do
    if global_hold_retired?() do
      Logger.warning(
        "[audit_gate] set_mode(:enforce) refused: there is no global hold; mode stays #{state.mode}"
      )

      emit(state, "enforce_refused", %{reason: "global_hold_retired", mode: state.mode})
      {:reply, {:error, :global_hold_retired}, state}
    else
      Logger.warning("[audit_gate] mode → enforce")
      {:reply, :ok, %{state | mode: :enforce}}
    end
  end

  def handle_call({:set_mode, mode}, _from, state) do
    Logger.warning("[audit_gate] mode → #{mode}")
    {:reply, :ok, %{state | mode: mode}}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(state.table)

    if state.active or state.cascade != nil,
      do: emit(state, "gate_reset", %{started_by: state.started_by})

    if state.expiry_ref, do: :erlang.cancel_timer(state.expiry_ref)
    {:reply, :ok, Map.merge(state, fresh_state(state.mode))}
  end

  @impl true
  def handle_info(
        {:audit_ttl, ref},
        %{expiry_ref: ref, active: true, expires_at: %DateTime{} = exp} = state
      ) do
    if DateTime.compare(DateTime.utc_now(), exp) != :lt do
      {_result, state} =
        do_clear(state, "ttl:#{state.started_by}", %{
          reason: "ttl_expired",
          expires_at: DateTime.to_iso8601(exp)
        })

      {:noreply, state}
    else
      {:noreply, schedule_expiry(state)}
    end
  end

  def handle_info({:audit_ttl, _stale}, state), do: {:noreply, state}

  defp do_clear(state, cleared_by, extra) do
    held = Enum.reverse(state.held)

    failed = Enum.count(held, fn entry -> flush_one(state, entry) != :ok end)
    :ets.delete(state.table, :active)
    :ets.delete(state.table, :expires_at)

    emit(
      state,
      "audit_cleared",
      Map.merge(
        %{
          cleared_by: cleared_by,
          started_by: state.started_by,
          held_count: length(held),
          failed_count: failed
        },
        extra
      )
    )

    Logger.warning(
      "[audit_gate] audit cleared by #{cleared_by} (#{length(held)} held job(s) released, #{failed} failed)"
    )

    {%{released: length(held), failed: failed},
     Map.merge(state, fresh_state(state.mode))
     |> Map.merge(%{cascade: state.cascade, cascade_held: state.cascade_held})}
  end

  @doc false
  def combined_expiry(state, now, new) do
    cond do
      not state.active ->
        new

      is_struct(state.expires_at, DateTime) and DateTime.compare(now, state.expires_at) != :lt ->
        new

      is_nil(state.expires_at) ->
        nil

      is_nil(new) ->
        nil

      DateTime.compare(new, state.expires_at) == :gt ->
        new

      true ->
        state.expires_at
    end
  end

  defp schedule_expiry(state) do
    if state.expiry_ref, do: :erlang.cancel_timer(state.expiry_ref)

    case state.expires_at do
      %DateTime{} = exp ->
        :ets.insert(state.table, {:expires_at, DateTime.to_unix(exp, :millisecond)})
        ref = make_ref()
        delay = max(DateTime.diff(exp, DateTime.utc_now(), :millisecond), 0)
        Process.send_after(self(), {:audit_ttl, ref}, min(delay, 4_000_000_000))
        %{state | expiry_ref: ref}

      _ ->
        :ets.delete(state.table, :expires_at)
        %{state | expiry_ref: nil}
    end
  end

  defp held_entry(state, job_id, channel, dispatch_fun, intent, gate, root) do
    recoverable = is_map(intent)

    emit(state, "held", %{
      job_id: job_id,
      channel: channel,
      gate: gate,
      correlation_root: root,
      recoverable: recoverable,
      intent: intent
    })

    if recoverable do
      Logger.info("[audit_gate] job #{job_id} held by #{gate} gate (channel=#{inspect(channel)})")
    else
      Logger.warning(
        "[audit_gate] job #{job_id} held by #{gate} gate (channel=#{inspect(channel)}) but is " <>
          "NOT restart-recoverable: its payload does not round-trip as JSON, so a restart " <>
          "before release will lose it"
      )
    end

    %{
      job_id: job_id,
      channel: channel,
      root: root,
      dispatch_fun: dispatch_fun,
      intent: intent,
      held_at: DateTime.utc_now(),
      recovered?: false
    }
  end

  defp flush_one(state, entry) do
    outcome =
      case dispatch_for(state, entry) do
        {:ok, fun} ->
          try do
            case fun.() do
              :ok -> :ok
              other -> {:error, other}
            end
          rescue
            e -> {:error, Exception.message(e)}
          catch
            kind, reason -> {:error, inspect({kind, reason})}
          end

        {:error, _} = err ->
          err
      end

    case outcome do
      :ok ->
        emit(state, "held_released", %{job_id: entry.job_id, outcome: "released"})
        :ok

      {:error, reason} ->
        Logger.error("[audit_gate] flush dispatch for #{entry.job_id} failed: #{inspect(reason)}")

        emit(state, "held_released", %{
          job_id: entry.job_id,
          outcome: "failed",
          reason: inspect(reason)
        })

        :error
    end
  end

  defp dispatch_for(_state, %{dispatch_fun: fun}) when is_function(fun, 0), do: {:ok, fun}

  defp dispatch_for(%{resolver: resolver}, %{intent: intent})
       when is_function(resolver, 1) and is_map(intent) do
    resolver.(intent)
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp dispatch_for(_state, _entry), do: {:error, :unrecoverable_hold}

  defp rehydrate(state, config_mode) do
    replayed = replay(state, config_mode)
    state = Map.merge(state, replayed)
    state = %{state | mode: retired_mode(state.mode, "replayed audit_started")}

    if state.cascade do
      :ets.insert(state.table, {:cascade, state.cascade.roots})

      Logger.warning(
        "[audit_gate] recovered an ACTIVE cascade hold from #{@stream} " <>
          "(started_by=#{state.cascade.started_by}, roots=#{inspect(MapSet.to_list(state.cascade.roots))}, " <>
          "held=#{length(state.cascade_held)}) — re-armed; release via release_correlations/1"
      )

      emit(state, "audit_recovered", %{
        gate: "cascade",
        started_by: state.cascade.started_by,
        held_count: length(state.cascade_held)
      })
    end

    cond do
      state.active and is_struct(state.expires_at, DateTime) and
          DateTime.compare(DateTime.utc_now(), state.expires_at) != :lt ->
        ets_value = if state.mode == :enforce, do: :enforce, else: :observe
        :ets.insert(state.table, {:active, ets_value})

        Logger.warning(
          "[audit_gate] audit #{state.started_by} expired at #{DateTime.to_iso8601(state.expires_at)} " <>
            "while the node was down — clearing it after boot instead of re-arming"
        )

        schedule_expiry(state)

      state.active ->
        ets_value = if state.mode == :enforce, do: :enforce, else: :observe
        :ets.insert(state.table, {:active, ets_value})

        Logger.warning(
          "[audit_gate] recovered an ACTIVE audit from #{@stream} " <>
            "(started_by=#{state.started_by}, mode=#{state.mode}, held=#{length(state.held)}) — " <>
            "gate re-armed; " <>
            if(state.expires_at,
              do: "it expires at #{DateTime.to_iso8601(state.expires_at)}",
              else: "it stays armed until clear_audit/1"
            )
        )

        emit(state, "audit_recovered", %{
          started_by: state.started_by,
          mode: state.mode,
          held_count: length(state.held),
          expires_at: state.expires_at && DateTime.to_iso8601(state.expires_at)
        })

        schedule_expiry(state)

      true ->
        state
    end
  end

  defp replay(%{replay: reader}, config_mode) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.map(fn e -> {Map.get(e, :type), Map.get(e, :payload) || %{}, Map.get(e, :at)} end)
    |> replay_state(config_mode)
  rescue
    e ->
      Logger.error(
        "[audit_gate] replay from #{@stream} failed (booting with NO recovered audit state): " <>
          Exception.message(e)
      )

      fresh_state(config_mode)
  end

  defp replay(_state, config_mode), do: fresh_state(config_mode)

  @spec replay_state([{String.t(), map(), term()}], atom()) :: map()
  def replay_state(events, config_mode) when is_list(events) do
    Enum.reduce(events, fresh_state(config_mode), fn event, acc ->
      try do
        apply_event(acc, event)
      rescue
        _ -> acc
      end
    end)
  end

  defp apply_event(state, {"audit_started", payload, at}) do
    mode = replay_mode(payload["mode"])
    started_at = replay_at(at)

    own =
      cond do
        is_binary(payload["expires_at"]) ->
          replay_at(payload["expires_at"])

        Map.has_key?(payload, "expires_at") ->
          nil

        is_struct(started_at, DateTime) and is_integer(guard_ttl_ms(payload["started_by"])) ->
          DateTime.add(started_at, guard_ttl_ms(payload["started_by"]), :millisecond)

        true ->
          nil
      end

    expires_at = combined_expiry(state, started_at || DateTime.utc_now(), own)

    %{
      state
      | active: true,
        expires_at: expires_at,
        mode: mode,
        started_by: payload["started_by"],
        started_at: replay_at(at),
        scope: replay_scope(payload["scope"]),
        recovered: true
    }
  end

  defp apply_event(state, {"held", payload, at}) do
    job_id = payload["job_id"]

    if is_binary(job_id) and job_id != "" do
      entry = %{
        job_id: job_id,
        channel: payload["channel"],
        root: payload["correlation_root"],
        dispatch_fun: nil,
        intent: if(is_map(payload["intent"]), do: payload["intent"], else: nil),
        held_at: replay_at(at),
        recovered?: true
      }

      if payload["gate"] == "cascade" do
        cascade =
          case {state.cascade, entry.root} do
            {nil, root} when is_binary(root) ->
              %{
                roots: MapSet.new([root]),
                started_by: "unknown (replay window truncated)",
                started_at: replay_at(at)
              }

            {cascade, root} when is_binary(root) ->
              cascade && %{cascade | roots: MapSet.put(cascade.roots, root)}

            {cascade, _} ->
              cascade
          end

        %{state | cascade: cascade, cascade_held: [entry | state.cascade_held]}
      else
        state =
          if state.active do
            state
          else
            %{
              state
              | active: true,
                started_by: "unknown (replay window truncated)",
                started_at: replay_at(at),
                recovered: true
            }
          end

        %{state | held: [entry | state.held]}
      end
    else
      state
    end
  end

  defp apply_event(state, {"held_released", payload, _at}) do
    %{
      state
      | held: Enum.reject(state.held, &(&1.job_id == payload["job_id"])),
        cascade_held: Enum.reject(state.cascade_held, &(&1.job_id == payload["job_id"]))
    }
  end

  defp apply_event(state, {"cascade_hold_started", payload, at}) do
    roots = payload["roots"] |> List.wrap() |> Enum.filter(&is_binary/1)

    cascade =
      case state.cascade do
        nil ->
          %{
            roots: MapSet.new(roots),
            started_by: payload["started_by"],
            started_at: replay_at(at)
          }

        cascade ->
          %{cascade | roots: MapSet.union(cascade.roots, MapSet.new(roots))}
      end

    %{state | cascade: cascade}
  end

  defp apply_event(state, {"cascade_hold_cleared", _payload, _at}) do
    %{state | cascade: nil, cascade_held: []}
  end

  defp apply_event(state, {"audit_extended", payload, _at}) do
    if state.active do
      %{
        state
        | expires_at:
            if(is_binary(payload["expires_at"]), do: replay_at(payload["expires_at"]), else: nil)
      }
    else
      state
    end
  end

  defp apply_event(state, {"audit_cleared", _payload, _at}) do
    %{
      state
      | active: false,
        started_by: nil,
        started_at: nil,
        scope: nil,
        held: [],
        recovered: false,
        expires_at: nil
    }
  end

  defp apply_event(state, {"gate_reset", _payload, _at}) do
    %{
      state
      | active: false,
        started_by: nil,
        started_at: nil,
        scope: nil,
        held: [],
        recovered: false,
        expires_at: nil,
        cascade: nil,
        cascade_held: []
    }
  end

  defp apply_event(state, _event), do: state

  defp retired_mode(:enforce, from) do
    if global_hold_retired?() do
      Logger.warning(
        "[audit_gate] #{from} asked for :enforce; there is no global hold — running :observe"
      )

      :observe
    else
      :enforce
    end
  end

  defp retired_mode(mode, _from), do: mode

  defp replay_mode("enforce"), do: :enforce
  defp replay_mode(:enforce), do: :enforce
  defp replay_mode(_), do: :observe

  defp replay_scope("all"), do: :all
  defp replay_scope(nil), do: :all
  defp replay_scope(scope), do: scope

  defp replay_at(%DateTime{} = at), do: at

  defp replay_at(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp replay_at(_), do: nil

  defp emit(%{emitter: emitter}, type, payload) when is_function(emitter, 3) do
    emitter.(@stream, type, payload)
    :ok
  rescue
    e ->
      Logger.warning("[audit_gate] emit #{type} failed: #{Exception.message(e)}")
      :ok
  end

  defp emit(_state, _type, _payload), do: :ok

  defp notify_cleared(%{on_cascade_cleared: fun}, info) when is_function(fun, 1) do
    fun.(info)
    :ok
  rescue
    e ->
      Logger.warning("[audit_gate] cascade-cleared notify failed: #{Exception.message(e)}")
      :ok
  end

  defp notify_cleared(_state, _info), do: :ok

  @spec notify_cascade_cleared(map()) :: :ok
  def notify_cascade_cleared(info) do
    if Process.whereis(Crane.Governance.CascadeGuard),
      do: Crane.Governance.CascadeGuard.note_released(info)

    if Process.whereis(Crane.Auditor.Reports),
      do: Crane.Auditor.Reports.cascade_cleared(info)

    :ok
  end

  defp age_seconds(%DateTime{} = started_at), do: DateTime.diff(DateTime.utc_now(), started_at)
  defp age_seconds(_), do: nil

  defp exempt?(channel, descriptor \\ %{}) do
    (Crane.Governance.Protected.channel?(channel) and
       Crane.Governance.EdgeExemption.edge?(descriptor)) or
      Crane.Governance.EdgeExemption.exempt?(channel, descriptor)
  end
end
