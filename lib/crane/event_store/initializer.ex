# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventStore.Initializer do
  @moduledoc """
  Runs the event store schema setup when the application starts. It is a supervised worker
  that calls the event store's create and init tasks with the configuration from
  Crane.EventStore.config(), and logs the outcome. It never keeps a process running, because
  start_link always returns :ignore. If setup raises or exits, the failure is logged as a
  warning and startup continues, so durable appends will fail until the database is reachable
  again.
  - child_spec/1: transient worker spec that starts start_link/0.
  - start_link/0: runs schema create and init quietly, then returns :ignore.
  """

  require Logger

  def child_spec(_opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, []},
      restart: :transient,
      type: :worker
    }
  end

  def start_link do
    config = Crane.EventStore.config()
    EventStore.Tasks.Create.exec(config, quiet: true)
    EventStore.Tasks.Init.exec(config, quiet: true)

    Logger.info("[event_store] schema initialized (eventstore schema in shared Postgres)")
    :ignore
  rescue
    e ->
      Logger.warning(
        "[event_store] init failed (durable appends will error until Postgres is back): " <>
          Exception.message(e)
      )

      :ignore
  catch
    :exit, reason ->
      Logger.warning("[event_store] init exited: #{inspect(reason)}")
      :ignore
  end
end
