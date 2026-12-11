# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Registry do
  @moduledoc """
  Holds the registry of mandates, which are time-limited grants that let a holder perform one
  action on a matching instance. Mandates live in a public ETS table. The registry answers
  permission checks against them and handles issuing, inheriting, consuming, revoking, and
  expiring them, with hop, TTL, and derivation limits on inherited grants. State changes are
  emitted to a governance stream, and live mandates are rehydrated from it on startup,
  skipping any record whose digest does not verify.
  - issue/2 and inherit/3 create mandates; inherit enforces the caps
  - check/4 returns the first active mandate matching holder, action, and instance
  - consume/3, revoke/4, and complete_cycle/2 close mandates
  - note_denied/2, note_authority_bypass/2, and note_standing_admission/2 emit governance
    events
  - a periodic sweep expires mandates past their expiry time
  """

  use GenServer

  use Crane.Introspectable,
    name: "mandate_registry",
    summary: "mandates currently registered, with holder and scope",
    via: :list

  require Logger

  alias Crane.Mandate

  @table :crane_mandates
  @stream "governance:mandate"
  @replay_limit 2_000
  @sweep_interval_ms 5 * 60 * 1000

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec issue(GenServer.server(), map()) :: {:ok, Mandate.t()} | {:error, term()}
  def issue(server \\ __MODULE__, attrs) when is_map(attrs) do
    GenServer.call(server, {:issue, attrs})
  end

  @spec check(String.t(), map(), String.t() | nil, keyword()) ::
          {:ok, Mandate.t()} | {:error, :no_mandate | :registry_down | :no_principal}
  def check(action, instance, holder, opts \\ [])

  def check(_action, _instance, holder, _opts) when not is_binary(holder),
    do: {:error, :no_principal}

  def check(action, instance, holder, opts) when is_binary(action) and is_map(instance) do
    table = Keyword.get(opts, :table, @table)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    try do
      table
      |> :ets.tab2list()
      |> Enum.map(fn {_id, m} -> m end)
      |> Enum.filter(&(&1.holder == holder and &1.action == action and &1.status == :active))
      |> Enum.filter(&(Mandate.live?(&1, now) and fits_instance?(&1, action, instance, opts)))
      |> Enum.sort_by(& &1.issued_at)
      |> case do
        [] -> {:error, :no_mandate}
        [m | _] -> {:ok, m}
      end
    rescue
      ArgumentError -> {:error, :registry_down}
    end
  end

  defp fits_instance?(mandate, action, instance, opts) do
    case {Keyword.get(opts, :lock_key), Keyword.get(opts, :call_params)} do
      {key, params} when is_list(key) and is_map(params) ->
        Mandate.fits_lock?(mandate, action, key, params)

      _ ->
        Mandate.fits?(mandate, action, instance)
    end
  end

  @spec inherit(GenServer.server(), String.t(), map()) :: {:ok, Mandate.t()} | {:error, term()}
  def inherit(server \\ __MODULE__, parent_id, attrs)
      when is_binary(parent_id) and is_map(attrs) do
    GenServer.call(server, {:inherit, parent_id, attrs})
  end

  @spec use(GenServer.server(), String.t(), map()) :: :ok
  def use(server \\ __MODULE__, id, ctx) when is_binary(id) and is_map(ctx) do
    GenServer.cast(server, {:use, id, ctx})
  end

  @spec consume(GenServer.server(), String.t(), String.t()) ::
          {:ok, Mandate.t()} | {:error, term()}
  def consume(server \\ __MODULE__, id, reason) when is_binary(id) do
    GenServer.call(server, {:close, id, :consumed, reason, nil})
  end

  @spec revoke(GenServer.server(), String.t(), String.t(), String.t()) ::
          {:ok, Mandate.t()} | {:error, term()}
  def revoke(server \\ __MODULE__, id, by, reason) when is_binary(id) do
    GenServer.call(server, {:close, id, :revoked, reason, by})
  end

  @spec complete_cycle(GenServer.server(), {atom(), String.t()} | map()) :: [String.t()]
  def complete_cycle(server \\ __MODULE__, cycle)

  def complete_cycle(server, {type, ref}), do: complete_cycle(server, %{type: type, ref: ref})

  def complete_cycle(server, %{type: type, ref: ref}) when is_atom(type) do
    GenServer.call(server, {:complete_cycle, type, ref})
  rescue
    e ->
      Crane.FailSoft.record("registry.complete_cycle", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("registry.complete_cycle", {:exit, reason})
      []
  end

  @spec note_authority_bypass(GenServer.server(), map()) :: :ok
  def note_authority_bypass(server \\ __MODULE__, payload) when is_map(payload) do
    GenServer.cast(server, {:authority_bypass, payload})
  end

  @spec note_denied(GenServer.server(), map()) :: :ok
  def note_denied(server \\ __MODULE__, payload) when is_map(payload) do
    GenServer.cast(server, {:denied, payload})
  end

  @spec note_standing_admission(GenServer.server(), map()) :: :ok
  def note_standing_admission(server \\ __MODULE__, payload) when is_map(payload) do
    GenServer.cast(server, {:standing_admission, payload})
  end

  @spec get(String.t(), keyword()) :: Mandate.t() | nil
  def get(id, opts \\ []) when is_binary(id) do
    table = Keyword.get(opts, :table, @table)

    case :ets.lookup(table, id) do
      [{_id, m}] -> m
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  @spec list(keyword()) :: [Mandate.t()]
  def list(opts \\ []) do
    table = Keyword.get(opts, :table, @table)

    :ets.tab2list(table)
    |> Enum.map(fn {_id, m} -> m end)
    |> Enum.filter(fn m ->
      Enum.all?([:holder, :status, :action], fn k ->
        case Keyword.fetch(opts, k) do
          {:ok, v} -> Map.get(m, k) == v
          :error -> true
        end
      end)
    end)
    |> Enum.sort_by(& &1.issued_at)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("registry.list", e)
      []
  end

  @spec live_for(String.t() | nil, keyword()) :: [Mandate.t()]
  def live_for(holder, opts \\ [])

  def live_for(holder, opts) when is_binary(holder) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    list(Keyword.put(opts, :holder, holder)) |> Enum.filter(&Mandate.live?(&1, now))
  end

  def live_for(_, _), do: []

  def table, do: @table

  def stream, do: @stream

  @impl true
  def init(opts) do
    table = Keyword.get(opts, :table, @table)
    ^table = :ets.new(table, [:named_table, :public, :set, read_concurrency: true])

    state = %{
      table: table,
      emitter: Keyword.get(opts, :emitter, fn _s, _t, _p -> :ok end),
      on_audit: Keyword.get(opts, :on_audit),
      sweep: Keyword.get(opts, :sweep, true),
      petition_sweep: Keyword.get(opts, :petition_sweep, false)
    }

    replayed = replay(Keyword.get(opts, :replay), table)

    if replayed > 0 do
      Logger.info("[mandate] rehydrated #{replayed} mandate(s) from #{@stream}")
    end

    if state.sweep, do: Process.send_after(self(), :sweep, @sweep_interval_ms)
    {:ok, state}
  end

  @impl true
  def handle_call({:issue, attrs}, _from, state) do
    with :ok <- authorise_source(attrs),
         {:ok, m} <- Mandate.new(attrs) do
      :ets.insert(state.table, {m.id, m})
      emit(state, "mandate_issued", Mandate.to_payload(m))

      Logger.info(
        "[mandate] issued #{m.id}: #{m.holder} may #{m.action} #{inspect(m.instance)} (#{m.source.type}) until #{m.cycle.type}:#{m.cycle.ref || "-"} / #{m.expires_at}"
      )

      {:reply, {:ok, m}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  def handle_call({:inherit, parent_id, attrs}, _from, state) do
    now = DateTime.utc_now()

    with [{_, %Mandate{} = parent}] <- :ets.lookup(state.table, parent_id),
         :ok <- inheritable(state.table, parent, attrs, now) do
      case Mandate.new(%{
             action: parent.action,
             instance: parent.instance,
             holder: Map.get(attrs, :holder),
             source: %{type: :inherited, ref: parent_id},
             cycle: Map.get(attrs, :cycle) || %{type: :window, ref: nil},
             ttl_seconds: bounded_ttl(parent, Map.get(attrs, :ttl_seconds), now),
             issued_by: "inherit:" <> (Map.get(attrs, :by) || parent.holder),
             note: Map.get(attrs, :note),
             origin: parent_id,
             hops: parent.hops + 1,
             now: now
           }) do
        {:ok, m} ->
          :ets.insert(state.table, {m.id, m})
          emit(state, "mandate_issued", Mandate.to_payload(m))

          if Map.get(attrs, :mode) == :transfer do
            close(state, parent, :consumed, "transferred to #{m.id}", Map.get(attrs, :by),
              cascade: false
            )
          end

          Logger.info(
            "[mandate] inherited #{m.id} from #{parent_id}: #{m.holder} may #{m.action} " <>
              "#{inspect(m.instance)} (hop #{m.hops}, #{Map.get(attrs, :mode) || :duplicate}) until #{m.expires_at}"
          )

          {:reply, {:ok, m}, state}

        {:error, _} = err ->
          {:reply, err, state}
      end
    else
      [] ->
        {:reply, {:error, :not_found}, state}

      {:error, reason} = err ->
        emit(state, "mandate_inherit_refused", %{
          parent: parent_id,
          holder: Map.get(attrs, :holder),
          reason: inspect(reason)
        })

        {:reply, err, state}
    end
  end

  def handle_call({:close, id, status, reason, by}, _from, state) do
    case :ets.lookup(state.table, id) do
      [] ->
        {:reply, {:error, :not_found}, state}

      [{_, %Mandate{status: s}}] when s != :active ->
        {:reply, {:error, {:not_active, s}}, state}

      [{_, m}] ->
        closed = close(state, m, status, reason, by)
        {:reply, {:ok, closed}, state}
    end
  end

  def handle_call({:complete_cycle, type, ref}, _from, state) do
    ids =
      state.table
      |> :ets.tab2list()
      |> Enum.map(fn {_id, m} -> m end)
      |> Enum.filter(&(&1.status == :active and &1.cycle == %{type: type, ref: ref}))
      |> Enum.flat_map(fn m ->
        if still_active?(state.table, m.id),
          do: [close(state, m, :consumed, "cycle #{type}:#{ref} completed", nil).id],
          else: []
      end)

    {:reply, ids, state}
  end

  @impl true
  def handle_cast({:use, id, ctx}, state) do
    case :ets.lookup(state.table, id) do
      [{_, %Mandate{status: :active} = m}] ->
        :ets.insert(state.table, {id, %{m | uses: m.uses + 1}})
        emit(state, "mandate_used", Map.merge(%{id: id, action: m.action, holder: m.holder}, ctx))

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_cast({:authority_bypass, payload}, state) do
    payload = Map.put(payload, :audit_required, true)
    emit(state, "mandate_authority_bypass", payload)

    Logger.warning(
      "[mandate] AUTHORITY BYPASS: #{payload[:principal]} used #{payload[:action]} #{inspect(payload[:instance])} with no mandate — audit required"
    )

    case state.on_audit do
      f when is_function(f, 1) ->
        try do
          f.(payload)
        rescue
          e -> Logger.error("[mandate] on_audit hook failed: #{Exception.message(e)}")
        catch
          :exit, r -> Logger.error("[mandate] on_audit hook exited: #{inspect(r)}")
        end

      _ ->
        :ok
    end

    {:noreply, state}
  end

  def handle_cast({:denied, payload}, state) do
    emit(state, "mandate_denied", payload)
    {:noreply, state}
  end

  def handle_cast({:standing_admission, payload}, state) do
    emit(state, "mandate_standing_admission", payload)
    {:noreply, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = DateTime.utc_now()

    state.table
    |> :ets.tab2list()
    |> Enum.each(fn {_id, m} ->
      if m.status == :active and not Mandate.live?(m, now) and still_active?(state.table, m.id),
        do: close(state, m, :expired, "expires_at passed", nil)
    end)

    if state.petition_sweep, do: Crane.Mandate.Petition.withdraw_stale(now: now)

    Process.send_after(self(), :sweep, @sweep_interval_ms)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp inheritable(table, %Mandate{} = parent, attrs, now) do
    max_hops = Map.get(attrs, :max_hops)
    cap = Map.get(attrs, :max_derivations, Crane.Delegation.Authority.max_derivations())
    holder = Map.get(attrs, :holder)

    cond do
      not is_binary(holder) or holder == "" ->
        {:error, {:missing, :holder}}

      parent.status != :active ->
        {:error, {:not_active, parent.status}}

      not Mandate.live?(parent, now) ->
        {:error, :expired}

      not is_integer(max_hops) ->
        {:error, {:missing, :max_hops}}

      parent.hops + 1 > max_hops ->
        {:error, {:hop_budget_exhausted, parent.hops + 1, max_hops}}

      Map.get(attrs, :mode) != :transfer and live_derivations(table, parent.id, now) >= cap ->
        {:error, {:derivation_cap, cap}}

      true ->
        :ok
    end
  end

  defp live_derivations(table, parent_id, now) do
    table
    |> :ets.tab2list()
    |> Enum.count(fn {_id, m} -> m.origin == parent_id and Mandate.live?(m, now) end)
  end

  defp bounded_ttl(%Mandate{expires_at: exp}, requested, now) do
    remaining =
      case DateTime.from_iso8601(exp) do
        {:ok, dt, _} -> max(div(DateTime.diff(dt, now, :microsecond), 1_000_000), 1)
        _ -> 1
      end

    min(requested || Mandate.default_ttl_seconds(), remaining)
  end

  defp authorise_source(attrs) do
    source = Map.get(attrs, :source) || Map.get(attrs, "source")

    case Mandate.normalize_source(source) do
      {:ok, %{type: :inherited}} ->
        {:error, :use_inherit}

      {:ok, %{type: :authority, ref: who}} ->
        if Mandate.authority?(who), do: :ok, else: {:error, {:not_an_authority, who}}

      {:ok, %{type: :economic}} ->
        Crane.Mandate.Economic.permit()

      {:ok, %{type: :probe, ref: capability}} ->
        Crane.Mandate.ProbeGrant.authorise(attrs, capability)

      _ ->
        :ok
    end
  end

  defp close(state, %Mandate{} = m, status, reason, by, opts \\ []) do
    closed = %{
      m
      | status: status,
        closed_at: DateTime.to_iso8601(DateTime.utc_now()),
        closed_reason: reason
    }

    :ets.insert(state.table, {m.id, closed})

    emit(state, "mandate_#{status}", %{
      id: m.id,
      action: m.action,
      holder: m.holder,
      reason: reason,
      by: by
    })

    if Keyword.get(opts, :cascade, true) do
      state.table
      |> :ets.tab2list()
      |> Enum.each(fn
        {_id, %Mandate{origin: origin, status: :active} = child} when origin == m.id ->
          close(state, child, status, "parent #{m.id} #{status}: #{reason}", by)

        _ ->
          :ok
      end)
    end

    closed
  end

  defp still_active?(table, id) do
    match?([{_, %Mandate{status: :active}}], :ets.lookup(table, id))
  end

  defp emit(state, type, payload) do
    state.emitter.(@stream, type, payload)
  rescue
    e -> Logger.error("[mandate] emit #{type} failed: #{Exception.message(e)}")
  end

  defp replay(nil, _table), do: 0

  defp replay(reader, table) when is_function(reader, 2) do
    now = DateTime.utc_now()

    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.reduce(0, fn e, count ->
      type = Map.get(e, :type) || Map.get(e, "type")
      payload = Map.get(e, :payload) || Map.get(e, "payload") || %{}
      replay_event(table, type, payload, now, count)
    end)
  rescue
    e ->
      Logger.error(
        "[mandate] replay from #{@stream} failed (starting empty): #{Exception.message(e)}"
      )

      0
  end

  defp replay_event(table, "mandate_issued", payload, now, count) do
    case Mandate.from_payload(payload) do
      {:ok, %Mandate{} = m} ->
        cond do
          not Mandate.intact?(m) ->
            Logger.error(
              "[mandate] replay REFUSED #{inspect(m.id)}: digest mismatch (record tampered or corrupt)"
            )

            count

          Mandate.live?(m, now) ->
            :ets.insert(table, {m.id, %{m | status: :active}})
            count + 1

          true ->
            :ets.insert(
              table,
              {m.id, %{m | status: :expired, closed_reason: "expired before replay"}}
            )

            count
        end

      {:error, reason} ->
        Logger.error("[mandate] replay skipped an unreadable mandate_issued: #{inspect(reason)}")
        count
    end
  end

  defp replay_event(table, "mandate_" <> status, payload, _now, count)
       when status in ["consumed", "revoked", "expired"] do
    id = Map.get(payload, :id) || Map.get(payload, "id")

    case is_binary(id) && :ets.lookup(table, id) do
      [{_, %Mandate{} = m}] ->
        :ets.insert(
          table,
          {id,
           %{
             m
             | status: String.to_existing_atom(status),
               closed_reason: Map.get(payload, :reason) || Map.get(payload, "reason")
           }}
        )

        max(count - 1, 0)

      _ ->
        count
    end
  end

  defp replay_event(table, "mandate_used", payload, _now, count) do
    id = Map.get(payload, :id) || Map.get(payload, "id")

    case is_binary(id) && :ets.lookup(table, id) do
      [{_, %Mandate{} = m}] -> :ets.insert(table, {id, %{m | uses: m.uses + 1}})
      _ -> :ok
    end

    count
  end

  defp replay_event(_table, _type, _payload, _now, count), do: count
end
