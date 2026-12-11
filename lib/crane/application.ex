# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Application do
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    Crane.Config.Overlay.apply!()
    Crane.Runtime.Hardening.harden_at_boot()

    port = Application.get_env(:crane, :http_port, 4001)
    Crane.EventLog.init_counter()
    Crane.Channels.StandingMedia.init_table()
    Crane.Jobs.LineageEffects.init_table()
    Crane.Jobs.Obligations.init_table()
    Crane.Needs.SpawnPolicy.init_table()
    Crane.Governance.SpawnProposal.ensure_memo()
    Crane.Governance.SpawnProposal.Triage.ensure_memo()
    Crane.Improvement.AuditFollowup.ensure_memo()
    Crane.Channels.MediaCallbacks.init_table()
    Crane.Jobs.Reading.init_table()
    Crane.Context.Provenance.init_table()
    Crane.ClarificationRouter.init_table()
    Crane.LogRedaction.install_telegram_token_filter()

    {repo_children, run_migrations?} = maybe_repo()

    children =
      [
        %{
          id: Crane.PersistenceSupervisor,
          type: :supervisor,
          start:
            {Supervisor, :start_link,
             [
               repo_children ++
                 [
                   %{
                     id: Crane.EventLog.Sup,
                     start:
                       {Task.Supervisor, :start_link, [[name: Crane.EventLog.TaskSupervisor]]}
                   }
                 ],
               [
                 strategy: :rest_for_one,
                 name: Crane.PersistenceSupervisor,
                 max_restarts: 10,
                 max_seconds: 60
               ]
             ]}
        },
        Crane.Initiatives,
        %{
          id: Crane.CoreSupervisor,
          type: :supervisor,
          start:
            {Supervisor, :start_link,
             [
               [
                 {Registry, keys: :unique, name: Crane.JobRegistry},
                 Crane.WorkRegistry,
                 Crane.Runtime.Clock,
                 Crane.FailSoft,
                 Crane.EventLog.FallbackBuffer,
                 Crane.StepBudget,
                 Crane.LlmBudget,
                 Crane.VendorBudget,
                 Crane.Vendor.HealthGate,
                 Crane.Vendor.ProfileHealth,
                 Crane.Vendor.Catalog,
                 Crane.ResourceBudget,
                 Crane.CostLedger,
                 Crane.Vendor.SpendCap,
                 {Crane.AuditGate,
                  [
                    emitter: &Crane.EventLog.append/3,
                    replay: &Crane.EventLog.recent/2,
                    resolver: &Crane.JobQueue.resolve_held_intent/1
                  ]},
                 Crane.CascadeLedger,
                 Crane.Governance.CascadeGuard,
                 Crane.KillGuard,
                 Crane.Governance.GrantGuard,
                 Crane.ContextBuffer,
                 Crane.Permissions.Switches,
                 Crane.ExpertiseDirectoryServer,
                 Crane.Discovery.Habit,
                 Crane.DataStore.Supervisor,
                 Crane.Governance.Ledger,
                 Crane.Governance.OverrideGuard,
                 Crane.Mandate.StandingReview,
                 {Crane.Governance.PipelineServer,
                  [
                    emitter: &Crane.EventLog.append/3,
                    on_override: &Crane.Auditor.Hooks.override/1,
                    on_passed: fn pipeline ->
                      Crane.Governance.Admission.on_pipeline_passed(pipeline)
                      Crane.Mandate.PrivilegeGrant.on_pipeline_passed(pipeline)
                      Crane.Mandate.StandingDerogation.on_pipeline_passed(pipeline)
                      Crane.DataStore.Access.on_pipeline_passed(pipeline)
                      Crane.Governance.SpawnProposal.on_pipeline_passed(pipeline)
                      Crane.Mandate.PetitionPassed.on_pipeline_passed(pipeline)
                      Crane.Mandate.Preapproval.claim_on_pass(pipeline)

                      try do
                        Crane.Governance.SoulPatch.on_pipeline_passed(pipeline)
                      rescue
                        _ -> :ok
                      end

                      Crane.Evolution.Ledger.poke({:pipeline, pipeline.id})
                    end,
                    on_resolved: fn pipeline ->
                      Crane.Mandate.PetitionWatch.on_pipeline_resolved(pipeline)

                      try do
                        Crane.Governance.SoulPatch.on_pipeline_resolved(pipeline)
                      rescue
                        _ -> :ok
                      end

                      Crane.Evolution.Ledger.poke({:pipeline, pipeline.id})
                    end,
                    on_opened: &Crane.Governance.Wake.on_pipeline_opened/1,
                    path:
                      Application.get_env(
                        :crane,
                        :pipeline_path,
                        "/data/governance/pipelines.json"
                      ),
                    replay: &Crane.EventLog.recent/2
                  ]},
                 {Crane.Governance.CouncilServer,
                  [emitter: &Crane.EventLog.append/3, replay: &Crane.EventLog.recent/2]},
                 {Crane.Governance.OpinionServer,
                  [emitter: &Crane.EventLog.append/3, replay: &Crane.EventLog.recent/2]},
                 {Crane.GroupsServer,
                  [emitter: &Crane.EventLog.append/3, replay: &Crane.EventLog.recent/2]},
                 Crane.InquiryServer,
                 Crane.Trace.Router,
                 {Crane.Evolution.Ledger, [replay: &Crane.EventLog.recent/2]},
                 Crane.Workshop.Supervisor,
                 {Crane.Mandate.Registry,
                  [
                    emitter: &Crane.EventLog.append/3,
                    replay: &Crane.EventLog.recent/2,
                    on_audit: &Crane.Auditor.Hooks.audited_act/1,
                    petition_sweep: true
                  ]},
                 {Crane.Mandate.PrivilegeRegistry,
                  [
                    emitter: &Crane.EventLog.append/3,
                    replay: &Crane.EventLog.recent/2,
                    on_audit: &Crane.Auditor.Hooks.audited_act/1,
                    on_revoked: &Crane.Mandate.PrivilegeRegistry.surface_revocation/1
                  ]},
                 Crane.Governance.GraphPatch.Enforcer,
                 %{
                   id: Crane.PhaseState,
                   start:
                     {Crane.PhaseState, :start_link,
                      [[name: Crane.PhaseState, emitter: &Crane.EventLog.append/3]]}
                 },
                 Crane.PhaseRejoin,
                 {Crane.Orchestrator.Engine, [replay: &Crane.EventLog.recent/2]},
                 Crane.Improvement.SystemSweep,
                 Crane.Improvement.RetroPgf,
                 Crane.Improvement.LiquidityPool,
                 Crane.Improvement.CuriosityLoop,
                 Crane.Evolution.Session,
                 Crane.Improvement.MemoryReconciler,
                 Crane.Improvement.ReflexionBridge.Scheduler,
                 Crane.Jobs.FixMemory.AutoFlip,
                 Crane.Channels.EngineerOutbox,
                 {Crane.Channels.Outbox, principal: "operator"},
                 Crane.Connectors.ErrorLog,
                 Crane.EventLog.ConsistencyChecker,
                 {Task.Supervisor, name: Crane.Channels.TaskSupervisor},
                 {Task.Supervisor, name: Crane.Background.TaskSupervisor}
               ],
               [
                 strategy: :one_for_one,
                 name: Crane.CoreSupervisor,
                 max_restarts: 3,
                 max_seconds: 30
               ]
             ]}
        },
        %{
          id: Crane.IntelligenceSupervisor,
          type: :supervisor,
          start:
            {Supervisor, :start_link,
             [
               [
                 Crane.EmbeddingServer,
                 Crane.ContextWorker,
                 Crane.Discovery.Index
               ],
               [
                 strategy: :rest_for_one,
                 name: Crane.IntelligenceSupervisor,
                 max_restarts: 5,
                 max_seconds: 60
               ]
             ]}
        },
        Crane.JobQueue,
        Crane.Auditor.Supervisor,
        Crane.AddressBoard,
        Crane.Orchestrator.WatchSeat,
        Crane.Planes,
        Crane.GlobalSoul,
        {Crane.CostBaselineReview, []},
        {Crane.Permissions.CharacterizationSweep, []},
        {Crane.Code.Builder, []}
      ] ++
        maybe_http(port) ++
        maybe_phase_shadow() ++
        maybe_telegram_bot() ++
        maybe_petition_watch()

    opts = [strategy: :one_for_one, name: Crane.Supervisor, max_restarts: 5, max_seconds: 120]
    result = Supervisor.start_link(children, opts)

    if run_migrations?, do: run_migrations()

    try do
      Task.Supervisor.start_child(
        Crane.EventLog.TaskSupervisor,
        &Crane.Needs.SpawnPolicy.replay/0
      )
    rescue
      e -> Logger.warning("[spawn_policy] boot replay not started: #{Exception.message(e)}")
    catch
      :exit, reason ->
        Logger.warning("[spawn_policy] boot replay not started: #{inspect(reason)}")
    end

    if Application.get_env(:crane, :routine_form_boot, true) do
      try do
        Task.Supervisor.start_child(Crane.EventLog.TaskSupervisor, fn ->
          Crane.Improvement.RoutineForm.boot()
        end)
      rescue
        e -> Logger.warning("[routine_form] boot not started: #{Exception.message(e)}")
      catch
        :exit, reason -> Logger.warning("[routine_form] boot not started: #{inspect(reason)}")
      end
    end

    if Application.get_env(:crane, :request_history_boot, true) do
      try do
        Task.Supervisor.start_child(Crane.EventLog.TaskSupervisor, fn ->
          Crane.Improvement.RequestHistory.tick()
        end)
      rescue
        e -> Logger.warning("[request_history] boot build not started: #{Exception.message(e)}")
      catch
        :exit, reason ->
          Logger.warning("[request_history] boot build not started: #{inspect(reason)}")
      end
    end

    try do
      Crane.PersistencePaths.log_audit()
    rescue
      e -> Logger.warning("[persistence] path audit failed: #{Exception.message(e)}")
    end

    try do
      Crane.SenderAllowlist.warn_malformed_hashes()
    rescue
      e -> Logger.warning("[sender_allowlist] hash entry check failed: #{Exception.message(e)}")
    end

    result
  end

  defp maybe_http(port) do
    if Application.get_env(:crane, :http_server, true),
      do: [{Bandit, plug: Crane.Router, port: port, ip: {0, 0, 0, 0}}],
      else: []
  end

  defp maybe_phase_shadow do
    if Application.get_env(:crane, :phase_shadow_enabled, false) do
      Logger.info("[crane] starting PhaseShadow (record-only phase acquisition)")
      [Crane.PhaseShadow]
    else
      []
    end
  end

  @doc false
  def telegram_mode do
    alias Crane.Channels.Telegram.BrokerAdapter

    cond do
      BrokerAdapter.enabled?() and Crane.SecretsBroker.configured?() ->
        {:broker, BrokerAdapter.placeholder_token()}

      BrokerAdapter.enabled?() ->
        {:disabled, :broker_managed_without_socket}

      true ->
        case Application.get_env(:ex_gram, :token) do
          token when is_binary(token) and token != "" -> {:direct, token}
          _ -> {:disabled, :no_token}
        end
    end
  end

  @doc false
  def maybe_telegram_bot do
    case telegram_mode() do
      {:broker, token} ->
        Application.put_env(:ex_gram, :adapter, Crane.Channels.Telegram.BrokerAdapter)
        Application.put_env(:ex_gram, :token, token)

        if System.get_env("TELEGRAM_BOT_TOKEN") do
          Logger.warning(
            "[crane] Telegram is broker-managed but TELEGRAM_BOT_TOKEN is still in this " <>
              "BEAM's environment -- unused here, still readable via /proc/<pid>/environ. " <>
              "Remove it from crane's unit."
          )
        end

        Logger.info("[crane] starting Telegram channel adapter (broker-managed)")
        telegram_children(token, get_me: false)

      {:direct, token} ->
        Logger.info("[crane] starting Telegram channel adapter")
        telegram_children(token, [])

      {:disabled, :broker_managed_without_socket} ->
        Logger.error(
          "[crane] CRANE_TELEGRAM_BROKER_MANAGED is set but no secrets broker socket is " <>
            "configured -- Telegram channel NOT started"
        )

        []

      {:disabled, :no_token} ->
        Logger.info("[crane] TELEGRAM_BOT_TOKEN not set — Telegram channel disabled")
        []
    end
  end

  defp telegram_children(token, bot_opts) do
    [
      %{
        id: Crane.ChannelSupervisor,
        type: :supervisor,
        start:
          {Supervisor, :start_link,
           [
             [
               {ExGram, []},
               {Crane.Channels.Telegram,
                [method: :polling, setup_commands: false, handler_mode: :sync, token: token] ++
                  bot_opts}
             ],
             [
               strategy: :rest_for_one,
               name: Crane.ChannelSupervisor,
               max_restarts: 20,
               max_seconds: 60
             ]
           ]}
      }
    ]
  end

  defp maybe_petition_watch do
    if Application.get_env(:crane, :petition_watch, true) do
      [Crane.Mandate.PetitionWatch]
    else
      []
    end
  end

  defp maybe_repo do
    url = Application.get_env(:crane, Crane.Repo, []) |> Keyword.get(:url, "")

    if url == "" do
      Logger.warning("[crane] DATABASE_URL not set — running without Postgres")
      {[], false}
    else
      {[Crane.Repo, Crane.EventStore.Initializer, Crane.EventStore], true}
    end
  end

  defp run_migrations do
    Task.start(fn ->
      :timer.sleep(200)

      try do
        {:ok, _, _} = Ecto.Migrator.with_repo(Crane.Repo, &Ecto.Migrator.run(&1, :up, all: true))
        Logger.info("[crane] migrations complete")
      rescue
        e -> Logger.error("[crane] migration failed: #{inspect(e)}")
      end
    end)
  end
end
