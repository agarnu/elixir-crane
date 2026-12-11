# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Budget do
  @moduledoc """
  Tracks how many auditor calls each session and the whole day may use, as a GenServer.
  check/2 reserves one call for a session and returns :ok, or an error when the session cap or
  the daily cap is reached, or when the server cannot be reached, in which case it fails
  closed. Counters reset when the UTC date changes. Caps default to 60 per session and 300 per
  day, and can be set by start options or application environment.
  - check/2 reserves one call for a session and returns :ok or an error
  - status/1 reports the current day, daily usage, caps, and per-session counts
  - reset/1 clears all counters
  - Caps come from the :per_session and :daily start options, or the :crane keys
    :auditor_budget_per_session and :auditor_budget_daily
  """

  use GenServer
  require Logger

  @default_per_session 60
  @default_daily 300

  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name, __MODULE__) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @spec check(GenServer.server(), String.t()) ::
          :ok | {:error, :audit_budget_exhausted | :audit_budget_down}
  def check(server \\ __MODULE__, session_id) when is_binary(session_id) do
    GenServer.call(server, {:check, session_id})
  catch
    :exit, _ -> {:error, :audit_budget_down}
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @impl true
  def init(opts) do
    {:ok,
     %{
       per_session_cap: Keyword.get(opts, :per_session, nil),
       daily_cap: Keyword.get(opts, :daily, nil),
       sessions: %{},
       day: today(),
       daily_used: 0
     }}
  end

  @impl true
  def handle_call({:check, session_id}, _from, state) do
    state = roll_day(state)
    used = Map.get(state.sessions, session_id, 0)

    cond do
      used >= per_session_cap(state) ->
        Logger.warning("[auditor] session #{session_id} hit its call reserve (#{used})")
        {:reply, {:error, :audit_budget_exhausted}, state}

      state.daily_used >= daily_cap(state) ->
        Logger.warning(
          "[auditor] the daily audit call reserve is exhausted (#{state.daily_used})"
        )

        {:reply, {:error, :audit_budget_exhausted}, state}

      true ->
        {:reply, :ok,
         %{
           state
           | sessions: Map.put(state.sessions, session_id, used + 1),
             daily_used: state.daily_used + 1
         }}
    end
  end

  def handle_call(:status, _from, state) do
    state = roll_day(state)

    {:reply,
     %{
       day: state.day,
       daily_used: state.daily_used,
       daily_cap: daily_cap(state),
       per_session_cap: per_session_cap(state),
       sessions: state.sessions
     }, state}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | sessions: %{}, daily_used: 0, day: today()}}
  end

  defp roll_day(state) do
    t = today()
    if t == state.day, do: state, else: %{state | day: t, daily_used: 0, sessions: %{}}
  end

  defp per_session_cap(%{per_session_cap: n}) when is_integer(n), do: n

  defp per_session_cap(_),
    do: Application.get_env(:crane, :auditor_budget_per_session, @default_per_session)

  defp daily_cap(%{daily_cap: n}) when is_integer(n), do: n
  defp daily_cap(_), do: Application.get_env(:crane, :auditor_budget_daily, @default_daily)

  defp today, do: Date.utc_today()
end
