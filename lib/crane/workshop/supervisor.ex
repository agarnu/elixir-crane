# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Workshop.Supervisor do
  @moduledoc """
  Supervises the workshop subsystem. It starts a process Registry, a DynamicSupervisor that
  hosts one server per workshop, and the Store process, using a rest_for_one strategy so a
  failure in an earlier child also restarts the children after it. start_server launches a
  workshop server and reuses an already-started pid, retrying briefly if that pid is no longer
  alive. resume restarts open workshops that have no running server and records failures
  without raising. The Store owns the workshop ETS table. When replay is enabled and the
  evolution subsystem is active, it rebuilds workshop state from recent event-log rows,
  resumes open workshops, and emits a rehydration event. It also runs caller-supplied
  functions inside its own process through a serialized call, turning exceptions and exits
  into an error tuple.
  - start_server/3: starts or reuses a workshop server under the dynamic supervisor.
  - resume/2: restarts open workshops that have no running server.
  - replay_limit/0: maximum number of event-log rows read at startup (20,000).
  - serialize/1: runs the given function in the Store process with a 60-second call timeout.
  """

  use Supervisor

  @dyn Crane.Workshop.DynamicSupervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    children = [
      {Registry, keys: :unique, name: Crane.Workshop.Registry},
      {DynamicSupervisor, strategy: :one_for_one, name: @dyn},
      {Crane.Workshop.Store, opts}
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end

  def start_server(record, opts \\ [], tries \\ 20) do
    case DynamicSupervisor.start_child(@dyn, {Crane.Workshop.Server, {record, opts}}) do
      {:ok, pid} ->
        {:ok, pid}

      {:error, {:already_started, pid}} when tries > 0 ->
        if Process.alive?(pid),
          do: {:ok, pid},
          else:
            (
              Process.sleep(10)
              start_server(record, opts, tries - 1)
            )

      {:error, {:already_started, pid}} ->
        {:ok, pid}

      :ignore ->
        {:error, :closed}

      other ->
        other
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  def resume(records, opts \\ []) do
    records
    |> Enum.filter(&Crane.Workshop.open?/1)
    |> Enum.flat_map(fn w ->
      if Crane.Workshop.Server.whereis(w["id"]) do
        []
      else
        Crane.Workshop.put(w)

        case start_server(w, opts) do
          {:ok, _} ->
            [w["id"]]

          other ->
            Crane.FailSoft.record("workshop.resume", other)
            []
        end
      end
    end)
  end
end

defmodule Crane.Workshop.Store do
  @moduledoc false

  use GenServer
  require Logger

  @replay_limit 20_000

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def replay_limit, do: @replay_limit

  def serialize(fun), do: GenServer.call(__MODULE__, {:serialize, fun}, 60_000)

  @impl true
  def init(opts) do
    if :ets.whereis(Crane.Workshop.table()) == :undefined do
      :ets.new(Crane.Workshop.table(), [:named_table, :public, :set, read_concurrency: true])
    end

    if Keyword.get(opts, :replay, true) and Crane.Evolution.active?(),
      do: {:ok, %{}, {:continue, :replay}},
      else: {:ok, %{}}
  end

  @impl true
  def handle_continue(:replay, state) do
    rows = Crane.EventLog.recent(Crane.Workshop.stream(), @replay_limit)
    records = rows |> Enum.reverse() |> Crane.Workshop.fold() |> Map.values()
    Enum.each(records, &Crane.Workshop.put/1)
    started = Crane.Workshop.Supervisor.resume(records)

    Logger.info(
      "[workshop] rehydrated #{length(records)} workshop(s) from #{length(rows)} row(s); resumed #{length(started)}"
    )

    Crane.Workshop.emit([], "workshops_rehydrated", %{
      "read" => length(rows),
      "workshops" => length(records),
      "resumed" => started,
      "window_cut" => length(rows) >= @replay_limit,
      "limit" => @replay_limit
    })

    {:noreply, state}
  rescue
    e ->
      Crane.FailSoft.record("workshop_store.replay", e)
      {:noreply, state}
  end

  @impl true
  def handle_call({:serialize, fun}, _from, state) do
    reply =
      try do
        fun.()
      rescue
        e ->
          Crane.FailSoft.record("workshop_store.serialize", e)
          {:error, :failed}
      catch
        :exit, reason ->
          Crane.FailSoft.record("workshop_store.serialize", {:exit, reason})
          {:error, :failed}
      end

    {:reply, reply, state}
  end
end
