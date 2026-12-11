# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.LiquidityPool do
  @moduledoc """
  Holds a per-actor allocation pool that is redistributed in periodic epochs. An epoch runs
  once enough sweep_completed events have arrived since the last one: idle actors have part of
  their balance reclaimed into the available pool, and the pool is then split evenly among
  actors whose agency tally meets a threshold. Grants, decays, transfers, and mode changes are
  appended to the event log. Transfers are validated, and in observe mode they are logged
  without moving balances.
  - balance/1 and balances/0 read allocations; balance/1 returns 0 in observe mode.
  - transfer/3 moves an amount between two actors.
  - set_mode/1 switches between :observe and :enforce.
  - check_epoch/0 runs an epoch check now.
  - Config keys: pool_size, grant_epochs, agency_threshold, decay_fraction, max_hold_epochs,
    mode, poll_interval_ms.
  """

  use GenServer
  require Logger

  alias Crane.EventLog
  alias Crane.ExpertiseDirectoryServer

  @stream "improvement:liquidity_pool"
  @sweep_stream "improvement:sweep"
  @default_pool_size 100
  @default_grant_epochs 5
  @default_agency_threshold 1
  @default_decay_fraction 0.50
  @default_max_hold_epochs 2
  @poll_interval_ms :timer.hours(1)
  @stream_read_limit 1000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: opts[:name] || __MODULE__)
  end

  @spec balance(String.t()) :: non_neg_integer()
  def balance(actor_id) when is_binary(actor_id) do
    GenServer.call(__MODULE__, {:balance, actor_id})
  end

  @spec transfer(String.t(), String.t(), pos_integer()) :: :ok | {:error, atom()}
  def transfer(from, to, amount)
      when is_binary(from) and is_binary(to) and is_integer(amount) and amount > 0 do
    GenServer.call(__MODULE__, {:transfer, from, to, amount})
  end

  @spec mode() :: :observe | :enforce
  def mode, do: GenServer.call(__MODULE__, :mode)

  @spec set_mode(:observe | :enforce) :: :ok
  def set_mode(new_mode) when new_mode in [:observe, :enforce] do
    GenServer.call(__MODULE__, {:set_mode, new_mode})
  end

  def check_epoch, do: GenServer.call(__MODULE__, :check_epoch, :timer.seconds(30))

  def last_epoch_at, do: GenServer.call(__MODULE__, :last_epoch_at)

  @spec balances() :: %{String.t() => non_neg_integer()}
  def balances, do: GenServer.call(__MODULE__, :balances)

  @impl true
  def init(opts) do
    config = %{
      pool_size:
        Keyword.get(
          opts,
          :pool_size,
          Application.get_env(:crane, :liquidity_pool_size, @default_pool_size)
        ),
      grant_epochs:
        Keyword.get(
          opts,
          :grant_epochs,
          Application.get_env(:crane, :liquidity_pool_grant_epochs, @default_grant_epochs)
        ),
      agency_threshold:
        Keyword.get(
          opts,
          :agency_threshold,
          Application.get_env(:crane, :liquidity_pool_agency_threshold, @default_agency_threshold)
        ),
      decay_fraction:
        Keyword.get(
          opts,
          :decay_fraction,
          Application.get_env(:crane, :liquidity_pool_decay_fraction, @default_decay_fraction)
        ),
      max_hold_epochs:
        Keyword.get(
          opts,
          :max_hold_epochs,
          Application.get_env(:crane, :liquidity_pool_max_hold_epochs, @default_max_hold_epochs)
        )
    }

    state = %{
      mode: Keyword.get(opts, :mode, Application.get_env(:crane, :liquidity_pool_mode, :observe)),
      balances: %{},
      last_transfer_epoch: %{},
      last_epoch_at: nil,
      epoch_count: 0,
      available_pool: config.pool_size,
      config: config,
      poll_interval_ms: Keyword.get(opts, :poll_interval_ms, @poll_interval_ms)
    }

    state = replay_last_epoch(state)
    schedule_check(state)

    Logger.info(
      "[liquidity_pool] started, mode=#{state.mode}, last epoch: #{inspect(state.last_epoch_at)}"
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:check_epoch, state) do
    state = maybe_run_epoch(state)
    schedule_check(state)
    {:noreply, state}
  end

  @impl true
  def handle_call({:balance, actor_id}, _from, state) do
    result =
      case state.mode do
        :observe -> 0
        :enforce -> Map.get(state.balances, actor_id, 0)
      end

    {:reply, result, state}
  end

  def handle_call({:transfer, from, to, amount}, _from, state) do
    case validate_transfer(from, to, amount, state) do
      :ok ->
        state = execute_transfer(from, to, amount, state)
        {:reply, :ok, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call(:mode, _from, state), do: {:reply, state.mode, state}

  def handle_call({:set_mode, new_mode}, _from, state) do
    if new_mode != state.mode do
      EventLog.append(@stream, "mode_changed", %{
        "from" => to_string(state.mode),
        "to" => to_string(new_mode)
      })

      Logger.info("[liquidity_pool] mode changed: #{state.mode} -> #{new_mode}")
    end

    {:reply, :ok, %{state | mode: new_mode}}
  end

  def handle_call(:check_epoch, _from, state) do
    state = maybe_run_epoch(state)
    {:reply, :ok, state}
  end

  def handle_call(:last_epoch_at, _from, state) do
    {:reply, state.last_epoch_at, state}
  end

  def handle_call(:balances, _from, state) do
    {:reply, state.balances, state}
  end

  defp replay_last_epoch(state) do
    case EventLog.recent(@stream, 1) do
      [%{at: at} | _] -> %{state | last_epoch_at: at}
      _ -> state
    end
  rescue
    _ -> state
  end

  defp schedule_check(state) do
    Process.send_after(self(), :check_epoch, state.poll_interval_ms)
  end

  defp maybe_run_epoch(state) do
    sweep_events = safe_sweep_events()
    events_since_last = filter_since(sweep_events, state.last_epoch_at)

    if length(events_since_last) >= state.config.grant_epochs do
      run_epoch(state)
    else
      state
    end
  end

  defp run_epoch(state) do
    now = DateTime.utc_now()
    epoch_num = state.epoch_count + 1
    {state, decay_events} = apply_decay(state, epoch_num)
    {state, grant_events} = apply_grants(state)
    epoch_id = "liquidity-epoch-#{epoch_num}"

    EventLog.append(@stream, "epoch_completed", %{
      "epoch_id" => epoch_id,
      "epoch_number" => epoch_num,
      "period" => %{"from" => state.last_epoch_at, "to" => now},
      "grants" => length(grant_events),
      "decays" => length(decay_events),
      "total_allocated" => state.balances |> Map.values() |> Enum.sum(),
      "available_pool" => state.available_pool,
      "mode" => to_string(state.mode)
    })

    Logger.info(
      "[liquidity_pool] #{epoch_id}: #{length(grant_events)} grants, " <>
        "#{length(decay_events)} decays, mode=#{state.mode}"
    )

    %{state | last_epoch_at: now, epoch_count: epoch_num}
  end

  defp apply_decay(state, current_epoch) do
    decay_fraction = state.config.decay_fraction
    max_hold = state.config.max_hold_epochs

    {new_balances, new_transfer_epochs, reclaimed, decay_events} =
      Enum.reduce(state.balances, {%{}, state.last_transfer_epoch, 0, []}, fn
        {actor_id, balance}, {bals, transfers, reclaimed_acc, events} ->
          last_transfer = Map.get(transfers, actor_id, 0)
          epochs_held = current_epoch - last_transfer

          if epochs_held >= max_hold and balance > 0 do
            decay_amount = max(trunc(balance * decay_fraction), 1)
            remaining = balance - decay_amount

            EventLog.append(@stream, "balance_decayed", %{
              "actor_id" => actor_id,
              "previous_balance" => balance,
              "decay_amount" => decay_amount,
              "remaining" => remaining,
              "epochs_held" => epochs_held,
              "mode" => to_string(state.mode)
            })

            event = %{actor_id: actor_id, decay_amount: decay_amount, remaining: remaining}

            if remaining > 0 do
              {Map.put(bals, actor_id, remaining), transfers, reclaimed_acc + decay_amount,
               [event | events]}
            else
              {bals, Map.delete(transfers, actor_id), reclaimed_acc + decay_amount,
               [event | events]}
            end
          else
            {Map.put(bals, actor_id, balance), transfers, reclaimed_acc, events}
          end
      end)

    state = %{
      state
      | balances: new_balances,
        last_transfer_epoch: new_transfer_epochs,
        available_pool: state.available_pool + reclaimed
    }

    {state, decay_events}
  end

  defp apply_grants(state) do
    actors = safe_list_actors()

    qualifying =
      Enum.filter(actors, fn %{id: id} ->
        safe_tally_agency(id) >= state.config.agency_threshold
      end)

    if qualifying == [] do
      {state, []}
    else
      per_actor = div(state.available_pool, length(qualifying))

      if per_actor == 0 do
        {state, []}
      else
        total_granted = per_actor * length(qualifying)

        {new_balances, grant_events} =
          Enum.reduce(qualifying, {state.balances, []}, fn %{id: actor_id}, {bals, events} ->
            current = Map.get(bals, actor_id, 0)
            new_balance = current + per_actor

            EventLog.append(@stream, "grant_allocated", %{
              "actor_id" => actor_id,
              "amount" => per_actor,
              "new_balance" => new_balance,
              "mode" => to_string(state.mode)
            })

            event = %{actor_id: actor_id, amount: per_actor}
            {Map.put(bals, actor_id, new_balance), [event | events]}
          end)

        state = %{
          state
          | balances: new_balances,
            available_pool: state.available_pool - total_granted
        }

        {state, grant_events}
      end
    end
  end

  @spec validate_transfer(String.t(), String.t(), pos_integer(), map()) ::
          :ok | {:error, :self_transfer | :insufficient_balance}
  def validate_transfer(from, to, _amount, _state) when from == to do
    {:error, :self_transfer}
  end

  def validate_transfer(from, _to, amount, state) do
    current = Map.get(state.balances, from, 0)

    if current >= amount do
      :ok
    else
      {:error, :insufficient_balance}
    end
  end

  defp execute_transfer(from, to, amount, state) do
    EventLog.append(@stream, "transfer_logged", %{
      "from" => from,
      "to" => to,
      "amount" => amount,
      "mode" => to_string(state.mode)
    })

    case state.mode do
      :observe ->
        state

      :enforce ->
        from_balance = Map.get(state.balances, from, 0) - amount
        to_balance = Map.get(state.balances, to, 0) + amount

        new_balances =
          state.balances
          |> Map.put(from, from_balance)
          |> Map.put(to, to_balance)

        new_transfer_epochs =
          state.last_transfer_epoch
          |> Map.put(from, state.epoch_count)
          |> Map.put(to, state.epoch_count)

        %{state | balances: new_balances, last_transfer_epoch: new_transfer_epochs}
    end
  end

  defp safe_sweep_events do
    EventLog.recent(@sweep_stream, @stream_read_limit)
    |> Enum.filter(fn e -> e.type == "sweep_completed" end)
  rescue
    e ->
      Crane.FailSoft.record("liquidity_pool.safe_sweep_events", e)
      []
  end

  @spec filter_since(list(map()), DateTime.t() | nil) :: list(map())
  def filter_since(events, nil), do: events

  def filter_since(events, since) do
    Enum.filter(events, fn e -> DateTime.compare(e.at, since) == :gt end)
  end

  defp safe_list_actors do
    ExpertiseDirectoryServer.list_actors()
  rescue
    e ->
      Crane.FailSoft.record("liquidity_pool.safe_list_actors", e)
      []
  end

  defp safe_tally_agency(actor_id) do
    ExpertiseDirectoryServer.tally_agency(actor_id)
  rescue
    e ->
      Crane.FailSoft.record("liquidity_pool.safe_tally_agency", e)
      0
  end
end
