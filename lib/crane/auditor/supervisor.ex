# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Supervisor do
  @moduledoc """
  Top-level supervisor for the auditor subsystem. It starts the session registry, a task
  supervisor, the Budget process, and the Docket, Freeze, and Reports processes, followed by a
  dynamic supervisor for auditor sessions and the Scheduler. Docket, Freeze, and Reports are
  configured with the event log's append and recent-read functions, and Freeze is also given a
  resolver for held job intents. Children use a one_for_one strategy, allowing up to 5
  restarts within 60 seconds.
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: Crane.Auditor.SessionRegistry},
      {Task.Supervisor, name: Crane.Auditor.TaskSupervisor},
      Crane.Auditor.Budget,
      {Crane.Auditor.Docket,
       [emitter: &Crane.EventLog.append/3, replay: &Crane.EventLog.recent/2]},
      {Crane.Auditor.Freeze,
       [
         emitter: &Crane.EventLog.append/3,
         replay: &Crane.EventLog.recent/2,
         resolver: &Crane.JobQueue.resolve_held_intent/1
       ]},
      {Crane.Auditor.Reports,
       [emitter: &Crane.EventLog.append/3, replay: &Crane.EventLog.recent/2]},
      {DynamicSupervisor, name: Crane.Auditor.SessionSupervisor, strategy: :one_for_one},
      Crane.Auditor.Scheduler
    ]

    Supervisor.init(children, strategy: :one_for_one, max_restarts: 5, max_seconds: 60)
  end
end
