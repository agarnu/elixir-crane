# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Freeze do
  @moduledoc """
  Holds new job dispatches while an auditor freeze is active and releases them when the freeze
  ends. Jobs whose attributes match a protected edge, an interactive channel, or an exemption
  selector are admitted. Everything else is held with its dispatch function or recoverable
  intent. Every freeze transition is appended to the public auditor stream and sent to the
  audit log. On start, the freeze state is rebuilt from that stream and re-armed with a
  recovery TTL. Freezes also expire on their TTL and are released when the owning audit
  session closes.

  - freeze/2 starts a freeze, and unfreeze/2 adds exemption selectors and flushes matching
    held jobs
  - release/2 and release_for_session/1 flush all held jobs and lift the freeze
  - admit_or_dispatch/4 gates a dispatch function and holds it when the freeze applies
  - check/2 and frozen_for?/2 report whether job attributes would be held
  - status/1 reports the freeze state and held job ids
  """

  use GenServer
  require Logger

  alias Crane.Auditor.Warrant

  @table :crane_auditor_freeze
  @stream "auditor:public"
  @replay_limit 500
  @default_ttl_ms 2 * 60 * 60_000
  @default_recovered_ttl_ms 15 * 60_000
  @selector_kinds ~w(channel actor plane correlation_root initiative job)

  @type selector :: {atom(), String.t()}
  @type attrs :: %{optional(atom()) => term()}

  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name, __MODULE__) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec check(attrs(), keyword()) :: :admit | :maybe_hold
  def check(attrs, opts \\ []) when is_map(attrs) do
    table = Keyword.get(opts, :table, @table)

    case :ets.lookup(table, :freeze) do
      [{:freeze, freeze}] -> if exempt?(attrs, freeze), do: :admit, else: :maybe_hold
      [] -> :admit
    end
  rescue
    _ -> :admit
  end

  @spec frozen_for?(attrs(), keyword()) :: boolean()
  def frozen_for?(attrs, opts \\ []) when is_map(attrs), do: check(attrs, opts) == :maybe_hold

  @spec active?(keyword()) :: boolean()
  def active?(opts \\ []) do
    table = Keyword.get(opts, :table, @table)
    :ets.lookup(table, :freeze) != []
  rescue
    _ -> false
  end

  @spec admit_or_dispatch(String.t(), attrs(), (-> term()), map() | nil) :: term()
  def admit_or_dispatch(job_id, attrs, dispatch_fun, intent) when is_function(dispatch_fun, 0) do
    GenServer.call(__MODULE__, {:admit_or_dispatch, job_id, attrs, dispatch_fun, intent})
  catch
    :exit, _ -> dispatch_fun.()
  end

  @spec freeze(Warrant.t(), keyword()) :: :ok | {:error, term()}
  def freeze(warrant, opts \\ []) do
    with {:ok, principal} <- Warrant.validate(warrant) do
      GenServer.call(__MODULE__, {:freeze, principal, session_of(warrant), opts})
    end
  end

  @spec unfreeze(Warrant.t(), selector() | String.t() | map()) :: :ok | {:error, term()}
  def unfreeze(warrant, selector) do
    with {:ok, principal} <- Warrant.validate(warrant),
         {:ok, sel} <- parse_selector(selector) do
      GenServer.call(__MODULE__, {:unfreeze, principal, sel})
    end
  end

  @spec release(Warrant.t(), String.t() | nil) :: {:ok, map()} | {:error, term()}
  def release(warrant, reason \\ nil) do
    with {:ok, principal} <- Warrant.validate(warrant) do
      GenServer.call(__MODULE__, {:release, principal, reason})
    end
  end

  @spec release_for_session(String.t()) :: :ok | :not_owner | :not_frozen
  def release_for_session(session_id) when is_binary(session_id) do
    GenServer.call(__MODULE__, {:release_for_session, session_id})
  catch
    :exit, _ -> :not_frozen
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @spec parse_selector(term()) :: {:ok, selector()} | {:error, :bad_selector}
  def parse_selector({kind, value}) when is_atom(kind) and is_binary(value) and value != "" do
    if to_string(kind) in @selector_kinds, do: {:ok, {kind, value}}, else: {:error, :bad_selector}
  end

  def parse_selector(%{"kind" => k, "value" => v}) when is_binary(k) and is_binary(v),
    do: parse_selector("#{k}:#{v}")

  def parse_selector(s) when is_binary(s) do
    case String.split(s, ":", parts: 2) do
      [k, v] when k in @selector_kinds and v != "" -> {:ok, {String.to_existing_atom(k), v}}
      _ -> {:error, :bad_selector}
    end
  end

  def parse_selector(_), do: {:error, :bad_selector}

  def describe_selector({kind, value}), do: "#{kind}:#{value}"

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    :ets.new(table, [:named_table, :protected, :set, read_concurrency: true])

    state = %{
      table: table,
      freeze: nil,
      held: [],
      ttl_ref: nil,
      emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
      replay: Keyword.get(opts, :replay, &Crane.EventLog.recent/2),
      resolver: Keyword.get(opts, :resolver, &Crane.JobQueue.resolve_held_intent/1),
      audit_fn: Keyword.get(opts, :audit_fn, &Crane.Audit.log/3)
    }

    {:ok, rehydrate(state)}
  end

  @impl true
  def handle_call({:admit_or_dispatch, job_id, attrs, dispatch_fun, intent}, _from, state) do
    cond do
      state.freeze == nil or exempt?(attrs, state.freeze) ->
        {:reply, dispatch_fun.(), state}

      true ->
        entry = %{
          job_id: job_id,
          attrs: attrs,
          dispatch_fun: dispatch_fun,
          intent: intent,
          held_at: DateTime.utc_now()
        }

        emit(state, "freeze_held", %{
          job_id: job_id,
          attrs: public_attrs(attrs),
          recoverable: is_map(intent),
          intent: intent
        })

        Crane.EventLog.append("job:#{job_id}", "enqueued", %{held: true, gate: "auditor_freeze"})

        Logger.info(
          "[auditor] job #{job_id} held by the freeze (#{inspect(public_attrs(attrs))})"
        )

        {:reply, :ok, %{state | held: [entry | state.held]}}
    end
  end

  def handle_call({:freeze, principal, session_id, opts}, _from, state) do
    include_interactive = Keyword.get(opts, :include_interactive, false) == true

    ttl =
      Keyword.get(
        opts,
        :ttl_ms,
        Application.get_env(:crane, :auditor_freeze_ttl_ms, @default_ttl_ms)
      )

    exempt =
      opts
      |> Keyword.get(:exempt, [])
      |> Enum.flat_map(fn s ->
        case parse_selector(s) do
          {:ok, sel} -> [sel]
          _ -> []
        end
      end)

    freeze = %{
      by: principal,
      session: session_id,
      since: DateTime.utc_now(),
      reason: Keyword.get(opts, :reason),
      exempt: exempt,
      include_interactive: include_interactive,
      recovered: false
    }

    state = arm(state, freeze, ttl)

    emit(state, "freeze_started", %{
      by: principal,
      session: session_id,
      reason: freeze.reason,
      exempt: Enum.map(exempt, &describe_selector/1),
      include_interactive: include_interactive,
      ttl_ms: ttl
    })

    Logger.warning(
      "[auditor] SYSTEM FREEZE by #{principal} (#{freeze.reason || "no reason given"}): new jobs held, " <>
        "running loops pause at their next step; exempt=#{inspect(Enum.map(exempt, &describe_selector/1))}"
    )

    {:reply, :ok, state}
  end

  def handle_call({:unfreeze, principal, selector}, _from, %{freeze: nil} = state) do
    _ = principal
    _ = selector
    {:reply, {:error, :not_frozen}, state}
  end

  def handle_call({:unfreeze, principal, selector}, _from, state) do
    freeze = %{state.freeze | exempt: Enum.uniq(state.freeze.exempt ++ [selector])}
    :ets.insert(state.table, {:freeze, freeze})

    {matching, rest} = Enum.split_with(Enum.reverse(state.held), &exempt?(&1.attrs, freeze))
    failed = Enum.count(matching, fn entry -> flush_one(state, entry) != :ok end)

    emit(state, "freeze_unfrozen", %{
      by: principal,
      selector: describe_selector(selector),
      released: length(matching),
      failed: failed
    })

    Logger.warning(
      "[auditor] subsector #{describe_selector(selector)} unfrozen by #{principal} (#{length(matching)} held job(s) released)"
    )

    {:reply, :ok, %{state | freeze: freeze, held: Enum.reverse(rest)}}
  end

  def handle_call({:release, principal, reason}, _from, %{freeze: nil} = state) do
    _ = {principal, reason}
    {:reply, {:error, :not_frozen}, state}
  end

  def handle_call({:release, principal, reason}, _from, state) do
    {:reply, {:ok, do_release(state, principal, reason)}, disarm(state)}
  end

  def handle_call({:release_for_session, session_id}, _from, state) do
    case state.freeze do
      nil ->
        {:reply, :not_frozen, state}

      %{session: ^session_id} ->
        _ = do_release(state, "auditor:" <> session_id, "audit session closed")
        {:reply, :ok, disarm(state)}

      _ ->
        {:reply, :not_owner, state}
    end
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       active: state.freeze != nil,
       by: state.freeze && state.freeze.by,
       session: state.freeze && state.freeze.session,
       since: state.freeze && state.freeze.since,
       reason: state.freeze && state.freeze.reason,
       exempt:
         if(state.freeze, do: Enum.map(state.freeze.exempt, &describe_selector/1), else: []),
       include_interactive: state.freeze && state.freeze.include_interactive,
       recovered: state.freeze && state.freeze.recovered,
       held_count: length(state.held),
       held_job_ids: state.held |> Enum.reverse() |> Enum.map(& &1.job_id)
     }, state}
  end

  def handle_call(:reset, _from, state) do
    if state.freeze, do: emit(state, "freeze_reset", %{by: state.freeze.by})
    :ets.delete_all_objects(state.table)
    if state.ttl_ref, do: Process.cancel_timer(state.ttl_ref)
    {:reply, :ok, %{state | freeze: nil, held: [], ttl_ref: nil}}
  end

  @impl true
  def handle_info(:freeze_ttl, %{freeze: nil} = state), do: {:noreply, state}

  def handle_info(:freeze_ttl, state) do
    Logger.warning("[auditor] freeze TTL expired — releasing")
    _ = do_release(state, "auditor:ttl", "freeze TTL expired")
    {:noreply, disarm(state)}
  end

  defp arm(state, freeze, ttl) do
    :ets.insert(state.table, {:freeze, freeze})
    if state.ttl_ref, do: Process.cancel_timer(state.ttl_ref)
    ref = Process.send_after(self(), :freeze_ttl, ttl)
    %{state | freeze: freeze, ttl_ref: ref}
  end

  defp disarm(state) do
    :ets.delete(state.table, :freeze)
    if state.ttl_ref, do: Process.cancel_timer(state.ttl_ref)
    %{state | freeze: nil, held: [], ttl_ref: nil}
  end

  defp do_release(state, principal, reason) do
    held = Enum.reverse(state.held)
    failed = Enum.count(held, fn entry -> flush_one(state, entry) != :ok end)

    emit(state, "freeze_released", %{
      by: principal,
      reason: reason,
      released: length(held),
      failed: failed,
      frozen_for_ms: DateTime.diff(DateTime.utc_now(), state.freeze.since, :millisecond)
    })

    Logger.warning(
      "[auditor] freeze released by #{principal} (#{length(held)} held job(s) released, #{failed} failed)"
    )

    %{released: length(held), failed: failed}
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
        emit(state, "freeze_held_released", %{job_id: entry.job_id, outcome: "released"})
        :ok

      {:error, reason} ->
        Logger.error("[auditor] freeze flush for #{entry.job_id} failed: #{inspect(reason)}")

        emit(state, "freeze_held_released", %{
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

  @doc false
  def exempt?(attrs, freeze) when is_map(attrs) and is_map(freeze) do
    protected? =
      Crane.Governance.Protected.attrs?(attrs) and Crane.Governance.EdgeExemption.edge?(attrs)

    interactive? = not freeze.include_interactive and interactive?(attrs)

    protected? or interactive? or Enum.any?(freeze.exempt, &selector_matches?(&1, attrs))
  end

  defp selector_matches?({:channel, c}, attrs), do: get(attrs, :channel) == c
  defp selector_matches?({:actor, a}, attrs), do: get(attrs, :actor_id) == a
  defp selector_matches?({:plane, p}, attrs), do: get(attrs, :plane_id) == p
  defp selector_matches?({:correlation_root, r}, attrs), do: get(attrs, :correlation_root) == r
  defp selector_matches?({:initiative, i}, attrs), do: get(attrs, :initiative) == i
  defp selector_matches?({:job, j}, attrs), do: get(attrs, :job_id) == j
  defp selector_matches?(_, _), do: false

  defp get(attrs, key), do: Map.get(attrs, key) || Map.get(attrs, to_string(key))

  defp interactive?(attrs) when is_map(attrs),
    do: Crane.Governance.EdgeExemption.exempt?(get(attrs, :channel), attrs)

  defp session_of({:session, id, _token}), do: id
  defp session_of(_), do: nil

  defp public_attrs(attrs) do
    attrs
    |> Map.take([
      :channel,
      :actor_id,
      :plane_id,
      :correlation_root,
      :initiative,
      :job_id,
      "channel",
      "actor_id",
      "plane_id",
      "correlation_root",
      "initiative",
      "job_id"
    ])
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
  end

  defp rehydrate(%{replay: reader} = state) when is_function(reader, 2) do
    events =
      reader.(@stream, @replay_limit)
      |> Enum.reverse()
      |> Enum.map(fn e ->
        {Map.get(e, :type) || Map.get(e, "type"),
         stringify(Map.get(e, :payload) || Map.get(e, "payload") || %{})}
      end)

    case replay_state(events) do
      %{freeze: nil} ->
        state

      %{freeze: freeze, held: held} ->
        ttl =
          Application.get_env(:crane, :auditor_freeze_recovered_ttl_ms, @default_recovered_ttl_ms)

        state = arm(state, %{freeze | recovered: true}, ttl)

        Logger.warning(
          "[auditor] recovered an ACTIVE freeze from #{@stream} (by=#{freeze.by}, held=#{length(held)}) — " <>
            "re-armed with a #{div(ttl, 60_000)} min TTL; release via Crane.Auditor.Freeze.release/2"
        )

        emit(state, "freeze_recovered", %{by: freeze.by, held_count: length(held), ttl_ms: ttl})
        %{state | held: held}
    end
  rescue
    e ->
      Logger.error(
        "[auditor] freeze replay failed (booting with no freeze): #{Exception.message(e)}"
      )

      state
  end

  defp rehydrate(state), do: state

  @doc false
  def replay_state(events) when is_list(events) do
    Enum.reduce(events, %{freeze: nil, held: []}, fn event, acc ->
      try do
        apply_event(acc, event)
      rescue
        _ -> acc
      end
    end)
  end

  defp apply_event(acc, {"freeze_started", p}) do
    %{
      acc
      | freeze: %{
          by: p["by"],
          session: p["session"],
          since: DateTime.utc_now(),
          reason: p["reason"],
          exempt:
            (p["exempt"] || [])
            |> Enum.flat_map(fn s ->
              case parse_selector(s) do
                {:ok, sel} -> [sel]
                _ -> []
              end
            end),
          include_interactive: p["include_interactive"] == true,
          recovered: true
        }
    }
  end

  defp apply_event(%{freeze: %{} = f} = acc, {"freeze_unfrozen", p}) do
    case parse_selector(p["selector"]) do
      {:ok, sel} -> %{acc | freeze: %{f | exempt: Enum.uniq(f.exempt ++ [sel])}}
      _ -> acc
    end
  end

  defp apply_event(acc, {"freeze_held", %{"job_id" => job_id} = p}) when is_binary(job_id) do
    entry = %{
      job_id: p["job_id"],
      attrs: p["attrs"] || %{},
      dispatch_fun: nil,
      intent: if(is_map(p["intent"]), do: p["intent"], else: nil),
      held_at: DateTime.utc_now()
    }

    freeze =
      acc.freeze ||
        %{
          by: "unknown (replay window truncated)",
          session: nil,
          since: DateTime.utc_now(),
          reason: nil,
          exempt: [],
          include_interactive: false,
          recovered: true
        }

    %{acc | freeze: freeze, held: [entry | acc.held]}
  end

  defp apply_event(acc, {"freeze_held_released", p}) do
    %{acc | held: Enum.reject(acc.held, &(&1.job_id == p["job_id"]))}
  end

  defp apply_event(_acc, {type, _p}) when type in ["freeze_released", "freeze_reset"],
    do: %{freeze: nil, held: []}

  defp apply_event(acc, _), do: acc

  defp stringify(m) when is_map(m), do: Map.new(m, fn {k, v} -> {to_string(k), v} end)
  defp stringify(_), do: %{}

  defp emit(state, type, payload) do
    payload = Crane.JsonSafe.sanitize(payload)
    state.emitter.(@stream, type, payload)
    state.audit_fn.("auditor", type, Map.drop(payload, [:intent, "intent"]))
    :ok
  rescue
    e ->
      Logger.warning("[auditor] freeze emit #{type} failed: #{Exception.message(e)}")
      :ok
  end
end
