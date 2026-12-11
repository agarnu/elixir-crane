# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

import Config
config :crane, instruction_reading_prefetch: config_env() != :test
config :crane, priors_intake: config_env() != :test
config :crane, authority_test_seam: config_env() == :test
config :crane, reply_coverage: config_env() != :test
config :crane, reply_coverage_record: true
config :crane, claim_reading_observe: false
config :crane, denial_binding_reading: config_env() != :test

config :crane,
  gap_notice_mode: if(config_env() == :test, do: :off, else: :observe),
  denial_recurrence_mode: if(config_env() == :test, do: :off, else: :observe)

config :crane, code_reader_battery_mode: if(config_env() == :test, do: :off, else: :observe)
config :crane, routine_shapes_mode: if(config_env() == :test, do: :off, else: :observe)

config :crane, :routine_shapes,
  window_days: 30,
  min_days: 3,
  resurface_days: 7,
  max_surfaced_per_tick: 5

config :crane, routine_profile_mode: if(config_env() == :test, do: :off, else: :observe)
config :crane, :routine_prefetch_keys, []
config :crane, :routine_form_boot, config_env() != :test
config :crane, request_history_mode: :off
config :crane, :request_history_keys, []
config :crane, :request_history_boot, config_env() != :test
config :crane, experiment_mode: if(config_env() == :test, do: :off, else: :on)
config :crane, :routine_tier_keys, []
config :crane, :routine_tier, audit_share: 0.25, window_days: 30, read_limit: 2_000
config :crane, routine_tier_audit_mode: if(config_env() == :test, do: :off, else: :observe)

config :crane, :routine_tier_outcomes, %{
  "curiosity_loop/gap-triage" => %{
    event: "gap_triaged",
    job_field: "job_id",
    label_field: "remedy",
    bad_labels: ["unreadable"]
  }
}

config :crane, trace_mode: if(config_env() == :test, do: :off, else: :observe)
config :crane, trace_enact_channels: []
config :crane, trace_closer_view_channels: []
config :crane, trace_triage_animation: :observe
config :crane, trace_activation_kinds: []
config :crane, trace_enact_search_tiers: false
config :crane, trace_closers: ["board-closer"]
config :crane, evolution_mode: if(config_env() == :test, do: :off, else: :observe)
config :crane, evolution_doors: %{}
config :crane, evolution_params: %{}
config :crane, orchestrator_watch_recruit: if(config_env() == :test, do: :observe, else: :trace)
config :crane, gap_notice_builders: config_env() != :test
config :crane, audit_followup_build_need: if(config_env() == :test, do: :off, else: :trace)
config :crane, code_judge_mode: :off
config :crane, evolution_reports_dir: "/data/governance/evolution/reports"
config :crane, evolution_report_notice: if(config_env() == :test, do: :off, else: :board)

config :crane,
  notebook_contradiction_mode: if(config_env() == :test, do: :off, else: :enact),
  reflexion_contradiction_mode: if(config_env() == :test, do: :off, else: :observe),
  reflexion_sources_backfill: config_env() != :test

config :crane,
  http_port: 4001,
  lease_timeout_ms: 30 * 60 * 1000,
  queue_timeout_ms: 15 * 60 * 1000,
  blackboard_path: "/data/blackboard.json",
  initiatives_path: "/data/initiatives.json",
  planes_path: "/data/planes.json",
  pipeline_path: "/data/governance/pipelines.json",
  soul_patch_backstop_timeout_hours: 24,
  soul_arbiter: "critic",
  soul_arbiter_deputy: "doubt",
  soul_review_targets: :own_and_voiceless,
  soul_review_max_section_chars: 6_000,
  pipeline_max_open: if(config_env() == :test, do: 1000, else: 50),
  work_complete_stale_seconds: 7 * 24 * 3600,
  work_complete_reask_seconds: 0,
  asked_before_mode: if(config_env() == :test, do: :off, else: :observe),
  roster_escalation_mode: if(config_env() == :test, do: :off, else: :enact),
  workgroup_floor_mode: if(config_env() == :test, do: :off, else: :enforce),
  workgroup_min_agentic: 3,
  decompose_backstop_timeout_hours: 48,
  audit_path: "/data/audit",
  eventlog_fallback_path: "/data/eventlog_fallback.ndjson",
  mcp_server_enabled: false,
  improvement_sweep_interval_hours: 168,
  improvement_sweep_early_trigger_count: 10,
  improvement_retropgf_rounds_per_group: 10,
  improvement_retropgf_min_evidence_events: 5,
  improvement_retropgf_credibility_delta_threshold: 0.05,
  liquidity_pool_mode: :observe,
  liquidity_pool_size: 1000,
  liquidity_pool_grant_epochs: 5,
  liquidity_pool_agency_threshold: 1,
  liquidity_pool_decay_fraction: 0.50,
  liquidity_pool_max_hold_epochs: 1,
  needs_join_mode: :enact,
  needs_join_max_wait_ms: 600_000,
  delegate_async_mode: :active,
  delegate_fanout_depth: 1,
  phase_fork_subjob_wip: :deny,
  phase_fork_root_limit: 4,
  cascade_retrip_window_ms: 10 * 60_000,
  cascade_hold_ttl_max_ms: 4 * 60 * 60_000,
  curiosity_loop_mode: if(config_env() == :test, do: :active, else: :observe),
  curiosity_event_trigger_mode: if(config_env() == :test, do: :off, else: :observe),
  curiosity_window_slots_utc: if(config_env() == :test, do: [], else: [{0, 0}, {12, 0}]),
  curiosity_shadow_grade_mode: if(config_env() == :test, do: :off, else: :on),
  governance_board_overview_chars: if(config_env() == :test, do: :infinity, else: nil),
  memory_reconciler_mode: :enact,
  memory_reconciler_interval_hours: 24,
  reflexion_bridge_mode: if(config_env() == :test, do: :off, else: :observe),
  reflexion_bridge_interval_hours: 168,
  self_knowledge_drift_mode: :enact,
  self_fingerprint_path: "/data/reflexion/self_fingerprint.json",
  notebook_staleness_mode: :enact,
  curiosity_review_writeback_mode: if(config_env() == :test, do: :off, else: :enact),
  curiosity_review_writeback_tag_principle: true,
  cost_ledger: []

config :ex_gram, token: nil

config :crane, Crane.Vendor.HealthGate,
  rehydrate: config_env() != :test,
  fallback_order: %{}

config :crane, Crane.Vendor.ModelRegistry,
  tier_weights: %{},
  profile_tier_weights: %{}

config :crane, Crane.Vendor.WithdrawalAlert, mode: if(config_env() == :test, do: :off, else: :on)
config :crane, Crane.Vendor.RoleHealth, mode: if(config_env() == :test, do: :off, else: :on)

config :crane, Crane.Vendor.BillingAlert,
  mode: if(config_env() == :test, do: :off, else: :on),
  recent_ms: 60 * 60 * 1000

config :crane, Crane.CostLedger.Alert, mode: if(config_env() == :test, do: :off, else: :on)

config :crane, Crane.Vendor.ProfileHealth,
  mode: if(config_env() == :test, do: :off, else: :enforce),
  tick_ms: if(config_env() == :test, do: nil, else: 60_000),
  rehydrate: config_env() != :test,
  enforce_deployment: false

config :crane, Crane.Vendor.Failure, wait_cap_ms: if(config_env() == :test, do: 0, else: 3_000)

config :ex_gram, adapter: ExGram.Adapter.Tesla

config :ex_gram, Tesla.Middleware.Logger,
  level: :info,
  format: {Crane.LogRedaction, :tesla_log_format}

config :tesla, ExGram.Adapter.Tesla, adapter: Tesla.Adapter.Hackney

config :crane, Crane.DataRepo,
  pool_size: 4,
  timeout: 15_000,
  queue_target: 200,
  queue_interval: 2_000

config :crane, Crane.Repo,
  pool_size: 5,
  timeout: 60_000

config :crane, Crane.EventStore,
  schema: "eventstore",
  column_data_type: "jsonb",
  serializer: Crane.EventStore.Serializer,
  types: EventStore.PostgresTypes,
  pool_size: 3

config :exla, :default_client, :host

config :crane,
  codeact_enabled: false,
  discover_mode: :observe,
  assignment_revision_mode: :observe,
  plan_reconsider_interval_ms: 6 * 60 * 60 * 1_000,
  plane_mode: :observe,
  electorate_resolvers: %{
    "plane_members" => {Crane.Planes, :member_ids},
    "group_members" => {Crane.GroupsServer, :member_ids},
    "global_members" => {Crane.GlobalSoul, :global_member_ids},
    "privilege_grant_electorate" => {Crane.Mandate.PrivilegeGrant, :electorate_ids},
    "stakeholders" => {Crane.Governance.Stakeholders, :member_ids},
    "escalated" => {Crane.Governance.RosterEscalation, :member_ids}
  },
  plane_secession_electorate: "arbiter",
  council_conviction_half_life_days: 30,
  governance_perception_enabled: true,
  groups_enabled: false,
  group_decay_days: 14,
  group_leader_term_days: 14,
  group_cap: 100,
  actor_group_cap: 10,
  discovery_floor: 3,
  discovery_factor: 1.0,
  codeact_allowed_actors: [],
  codeact_capabilities: [],
  write_workspace: ["/data/artifact-features", "/tmp"],
  interaction_window_days: 7,
  credibility_replay_mode: :observe,
  credibility_replay_window_days: 30,
  interaction_decay_interval_ms: 6 * 3_600_000

config :crane, orchestrator_watch_mode: :off
