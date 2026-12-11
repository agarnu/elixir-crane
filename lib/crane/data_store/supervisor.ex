# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.Supervisor do
  @moduledoc """
  Top-level supervisor for the data store subsystem. When a database is configured, it starts
  the bootstrap process and the data repo first, then a unique-key process registry and a
  dynamic supervisor that hosts one store process per entry (capped at 64 children). Without a
  database, only the registry and dynamic supervisor run. It uses the rest_for_one strategy,
  so a failure in an earlier child restarts the children after it.

  The rehydration worker runs only when a database is configured. Once the repo is available,
  it waits up to 10 seconds for the expertise directory to load, starts a store process for
  each stored soul, and logs how many stores started and how many failed to start. It then
  returns :ignore and does not stay running.
  """
  use Supervisor

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    db? = Crane.DataStore.database_configured?()

    children =
      if db?, do: [Crane.DataStore.Bootstrap, Crane.DataRepo], else: []

    children =
      children ++
        [
          {Registry, keys: :unique, name: Crane.DataStore.Registry},
          {DynamicSupervisor,
           name: Crane.DataStore.StoreSupervisor, strategy: :one_for_one, max_children: 64}
        ] ++ if(db?, do: [Crane.DataStore.Rehydrator], else: [])

    Supervisor.init(children, strategy: :rest_for_one)
  end
end

defmodule Crane.DataStore.Rehydrator do
  @moduledoc false
  require Logger

  @await_loaded_ms 10_000

  def child_spec(_opts),
    do: %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, []},
      restart: :transient,
      type: :worker
    }

  def start_link do
    if Crane.DataStore.available?() do
      loaded = Crane.ExpertiseDirectoryServer.await_loaded(@await_loaded_ms)

      {started, failed} =
        Crane.DataStore.store_souls()
        |> Enum.map(fn {id, _soul} -> {id, Crane.DataStore.start_server(id)} end)
        |> Enum.split_with(fn {_id, r} -> match?({:ok, _}, r) end)

      Enum.each(failed, fn {id, r} ->
        Logger.warning(
          "[data_store] phantom store #{id}: soul registered, process not started (#{inspect(r) |> String.slice(0, 160)})"
        )
      end)

      Logger.info(
        "[data_store] #{length(started)} store(s) started#{if failed != [], do: ", #{length(failed)} phantom", else: ""}" <>
          if(loaded == :ok, do: "", else: " — directory NOT fully loaded, stores may be missing")
      )
    else
      Logger.warning("[data_store] repo not running — no stores started")
    end

    :ignore
  end
end
