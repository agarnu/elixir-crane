# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Switches do
  @moduledoc """
  The inventory of crane's mode switches: one hand-written table of every switch the node
  reads, what it gates, its allowed values, its default when nothing is configured, and the
  value in force right now.

  Each row has:

    * `env`     - the environment variable that sets it (`nil` when it is set only in
                  `config/config.exs`);
    * `key`     - the application-env key under `:crane` (a list for a nested key, `nil`
                  when the variable is read directly by its module);
    * `values`  - the allowed values (`nil` when the reader accepts a free-form list);
    * `default` - the seed default: the value with no environment and no installer preset;
    * `class`   - `core`, `autonomy`, `safety`, `channel` or `experimental`;
    * `gates`   - one sentence on what the switch controls.

  The installer's autonomy presets set some of these switches explicitly; everything else
  keeps the seed default. `GET /switches` serves `inventory/0` as JSON, and
  `docs/SWITCHES.md` is generated from `markdown/0` by `mix crane.switches.doc`.
  """

  @classes ~w(core autonomy safety channel experimental)

  @switches [
    # ── the installer's choices ──
    %{
      env: "CRANE_CURIOSITY_MODE",
      key: :curiosity_loop_mode,
      values: ~w(active observe off),
      default: "observe",
      class: "autonomy",
      gates:
        "The self-investigation loop and its event trigger: active dispatches investigation jobs (in two windows a day), observe records what it would dispatch, off does neither."
    },
    %{
      env: "CRANE_AUDITOR_SCHEDULE",
      key: :auditor_scheduler,
      values: ~w(on off),
      default: "on",
      class: "safety",
      gates:
        "Whether the audit committee convenes itself for the daily docket review and the weekly review; off leaves operator-called and emergency audits working."
    },
    %{
      env: "CRANE_ORCHESTRATOR_WATCH_MODE",
      key: :orchestrator_watch_mode,
      values: ~w(off observe),
      default: "off",
      class: "experimental",
      gates:
        "The periodic watch seat that reads the orchestrator's activity and records what it would do (it has no lever)."
    },
    %{
      env: "CRANE_SANDBOX_REQUIRE_FENCE",
      key: :sandbox_require_fence,
      values: ~w(true false),
      default: "true",
      class: "safety",
      gates:
        "Whether code_act refuses to run when the kernel fence (Landlock) is unavailable; false runs unfenced and marks every result so."
    },
    %{
      env: "CRANE_MEMORY_LESSONS",
      key: :memory_lessons,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates:
        "Whether a lesson is extracted after each job and relevant lessons are shown to later jobs."
    },
    %{
      env: "CRANE_EVOLUTION_MODE",
      key: :evolution_mode,
      values: ~w(enact observe off),
      default: "observe",
      class: "autonomy",
      gates:
        "Whether a self-change that passed its door is carried out (enact) or only recorded (observe)."
    },
    %{
      env: "CRANE_EVOLUTION_DOORS_OBSERVE",
      key: :evolution_doors,
      values: ~w(script soul role form experiment code spawn close),
      default: "",
      class: "autonomy",
      gates: "Doors held to record-only while the evolution mode is enact (comma-separated)."
    },
    %{
      env: "CRANE_TRACE_ACTIVATION_KINDS",
      key: :trace_activation_kinds,
      values: nil,
      default: "",
      class: "autonomy",
      gates:
        "Which kinds of open need wake an actor to answer it (all, or a comma-separated list of trace kinds); empty wakes none."
    },
    %{
      env: "CRANE_TRACE_TRIAGE_ANIMATION",
      key: :trace_triage_animation,
      values: ~w(enact observe),
      default: "observe",
      class: "autonomy",
      gates: "Whether a capability gap launches a triage job."
    },
    %{
      env: "CRANE_TRACE_ENACT_SEARCH_TIERS",
      key: :trace_enact_search_tiers,
      values: ~w(true false),
      default: "false",
      class: "autonomy",
      gates:
        "Whether a need may wake an actor found by search, not only one that declared interest."
    },
    %{
      env: "CRANE_GAP_NOTICE_MODE",
      key: :gap_notice_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "autonomy",
      gates: "Whether a detected capability gap becomes an open need."
    },
    %{
      env: "CRANE_AUDIT_FOLLOWUP_MODE",
      key: :audit_followup_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "autonomy",
      gates: "Whether the audit committee's recommendations become open needs."
    },
    %{
      env: "CRANE_SPAWN_TRIAGE_MODE",
      key: :spawn_triage_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "autonomy",
      gates: "Whether capability gaps are triaged by the triage actor."
    },
    %{
      env: "CRANE_DENIAL_RECURRENCE",
      key: :denial_recurrence_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "autonomy",
      gates: "Whether a permission denial that keeps recurring is raised as a need."
    },
    %{
      env: "CRANE_CODE_JUDGE_MODE",
      key: :code_judge_mode,
      values: ~w(enact observe off),
      default: "off",
      class: "autonomy",
      gates: "Whether a judge job is run for each filed code proposal."
    },
    %{
      env: "CRANE_WAKE_MODE",
      key: :wake_mode,
      values: ~w(observe enact off),
      default: "enact",
      class: "core",
      gates: "Whether an idle actor is woken to cast its vote."
    },
    %{
      env: "CRANE_REQUEST_HISTORY_MODE",
      key: :request_history_mode,
      values: ~w(observe off),
      default: "off",
      class: "experimental",
      gates: "A \"how this went before\" note for recurring requests."
    },
    %{
      env: "CRANE_COST_LEDGER_MODE",
      key: [:cost_ledger, :mode],
      values: ~w(observe alert enforce),
      default: "enforce",
      class: "safety",
      gates:
        "The spending caps: enforce refuses calls over a cap, alert only warns, observe only records."
    },
    # ── autonomy and self-improvement ──
    %{
      env: "CRANE_EVOLUTION_REPORT_NOTICE",
      key: :evolution_report_notice,
      values: ~w(board_and_operator board off),
      default: "board",
      class: "autonomy",
      gates: "Where the evolution report is announced."
    },
    %{
      env: "CRANE_TRACE_MODE",
      key: :trace_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "autonomy",
      gates: "Whether open needs (traces) are recorded; the activation switches above decide who acts on them."
    },
    %{
      env: "CRANE_GAP_NOTICE_BUILDERS",
      key: :gap_notice_builders,
      values: ~w(true false),
      default: "true",
      class: "autonomy",
      gates: "Whether gap needs are also offered to builder actors."
    },
    %{
      env: "CRANE_AUDIT_FOLLOWUP_BUILD_NEED",
      key: :audit_followup_build_need,
      values: ~w(trace off),
      default: "trace",
      class: "autonomy",
      gates: "Whether an audit recommendation that needs building is posted as a build need."
    },
    %{
      env: "CRANE_SPAWN_TRIAGE_NAMING_ROUTE",
      key: :spawn_triage_naming_route,
      values: ~w(enact off),
      default: "enact",
      class: "autonomy",
      gates: "Whether spawn triage may name a new actor through the naming route."
    },
    %{
      env: "CRANE_ROUTINE_SHAPES_MODE",
      key: :routine_shapes_mode,
      values: ~w(observe off),
      default: "observe",
      class: "experimental",
      gates: "Recording the recurring shapes of requests."
    },
    %{
      env: "CRANE_ROUTINE_PROFILE_MODE",
      key: :routine_profile_mode,
      values: ~w(observe off),
      default: "observe",
      class: "experimental",
      gates: "Profiling routine requests for prefetching."
    },
    %{
      env: "CRANE_ROUTINE_TIER_AUDIT_MODE",
      key: :routine_tier_audit_mode,
      values: ~w(observe off),
      default: "observe",
      class: "experimental",
      gates: "Sampling routine work on a cheaper model tier for audit."
    },
    %{
      env: "CRANE_ORCHESTRATOR_WATCH_RECRUIT",
      key: :orchestrator_watch_recruit,
      values: ~w(trace observe),
      default: "trace",
      class: "experimental",
      gates: "How the watch seat asks for help when it is on: by posting a need, or only recording."
    },
    %{
      env: "CRANE_SELF_IMPROVEMENT_PLANE",
      key: :plane_seed_bindings,
      values: nil,
      default: "bootstrap,critic,doubt,analyst,researcher,security-reviewer,grilling",
      class: "autonomy",
      gates: "The actors bound to the self-improvement plane at boot (empty binds none)."
    },
    %{
      env: "CRANE_CURIOSITY_WINDOW_SLOTS",
      key: :curiosity_window_slots_utc,
      values: nil,
      default: "00:00,12:00",
      class: "autonomy",
      gates: "The UTC clock times of the curiosity loop's dispatch windows (HH:MM list, or off)."
    },
    %{
      env: nil,
      key: :curiosity_shadow_grade_mode,
      values: ~w(on off),
      default: "on",
      class: "autonomy",
      gates: "Grading each curiosity dispatch's trigger after the fact."
    },
    %{
      env: nil,
      key: :curiosity_review_writeback_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "Writing a curiosity review's outcome back to the topic queue."
    },
    %{
      env: nil,
      key: :experiment_mode,
      values: ~w(on off),
      default: "on",
      class: "autonomy",
      gates: "Running governed experiments."
    },
    %{
      env: nil,
      key: :memory_reconciler_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "The daily pass that reconciles actor notebooks with the lesson store."
    },
    %{
      env: nil,
      key: :self_knowledge_drift_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "Noticing at boot what changed in the node's own code since the last boot."
    },
    %{
      env: nil,
      key: :notebook_staleness_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "Marking notebook entries that have gone stale."
    },
    %{
      env: nil,
      key: :notebook_contradiction_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "Flagging notebook entries that contradict each other."
    },
    %{
      env: nil,
      key: :reflexion_contradiction_mode,
      values: ~w(enact observe off),
      default: "observe",
      class: "autonomy",
      gates: "Flagging stored lessons that contradict each other."
    },
    %{
      env: nil,
      key: :reflexion_bridge_mode,
      values: ~w(propose observe off),
      default: "observe",
      class: "autonomy",
      gates: "Proposing soul changes from recurring lessons."
    },
    %{
      env: nil,
      key: :sweep_escalation_closer_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "Closing improvement-sweep escalations that went unanswered past their grace period."
    },
    %{
      env: nil,
      key: :liquidity_pool_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "experimental",
      gates: "The improvement liquidity pool that funds actors from retroactive grants."
    },
    %{
      env: nil,
      key: :credibility_replay_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "experimental",
      gates: "Replaying past outcomes to recompute actor credibility."
    },
    %{
      env: nil,
      key: :soul_upstream_sync_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "Syncing enacted soul changes back to the baked actor documents' upstream copy."
    },
    %{
      env: nil,
      key: :code_reader_draw_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "autonomy",
      gates: "Drawing reader actors to review a code proposal."
    },
    %{
      env: nil,
      key: :code_reader_battery_mode,
      values: ~w(off observe enact),
      default: "observe",
      class: "experimental",
      gates: "Running the reader battery over code proposals."
    },
    %{
      env: "FIX_MEMORY_MODE",
      key: :fix_memory_mode,
      values: ~w(off observe enact),
      default: "observe",
      class: "experimental",
      gates: "Remembering fixes that worked and offering them to similar later failures."
    },
    %{
      env: "REFLEXION_HOLDOUT_PERCENT",
      key: :reflexion_holdout_percent,
      values: nil,
      default: "0",
      class: "experimental",
      gates: "The share of jobs (0-100) that run without lessons, to measure whether lessons help."
    },
    # ── governance and safety ──
    %{
      env: "CRANE_GRAPH_PATCH_MODE",
      key: :graph_patch_mode,
      values: ~w(observe enforce),
      default: "enforce",
      class: "safety",
      gates: "Whether changes to the permission graph must pass their governance check."
    },
    %{
      env: "CRANE_CODE_LADDER",
      key: :code_ladder,
      values: nil,
      default: "r1..r4 mentored",
      class: "safety",
      gates: "How much autonomy each rung of the code-change ladder has."
    },
    %{
      env: "CRANE_CODEACT_ENABLED",
      key: :codeact_enabled,
      values: ~w(true false),
      default: "false",
      class: "safety",
      gates: "Whether the code_act tool (model-written Python in a sandbox) is available at all."
    },
    %{
      env: "CRANE_CODEACT_ACTORS",
      key: :codeact_allowed_actors,
      values: nil,
      default: "",
      class: "safety",
      gates: "The actors allowed to call code_act (comma-separated, or all)."
    },
    %{
      env: "CRANE_CODEACT_CAPS",
      key: :codeact_capabilities,
      values: ~w(subprocess network),
      default: "",
      class: "safety",
      gates: "Extra capabilities code_act may grant: starting processes, opening network connections."
    },
    %{
      env: "CRANE_TRUSTED_ORIGIN_CIDRS",
      key: nil,
      values: nil,
      default: "127.0.0.0/8",
      class: "safety",
      gates:
        "The networks the HTTP API answers (comma-separated CIDRs); an explicitly empty value turns the check off."
    },
    %{
      env: "LLM_BUDGET_ENFORCE",
      key: :llm_budget_enforce,
      values: ~w(true false),
      default: "false",
      class: "safety",
      gates: "Whether the call-count breaker refuses calls once tripped."
    },
    %{
      env: "LLM_BUDGET_AUTOARM",
      key: :llm_budget_autoarm,
      values: ~w(true false),
      default: "false",
      class: "safety",
      gates: "Arming the local-model call-count breaker automatically."
    },
    %{
      env: "VENDOR_BUDGET_AUTOARM",
      key: :vendor_budget_autoarm,
      values: ~w(true false),
      default: "false",
      class: "safety",
      gates: "Arming the provider call-count breaker automatically."
    },
    %{
      env: nil,
      key: :cascade_guard_mode,
      values: ~w(observe enforce),
      default: "enforce",
      class: "safety",
      gates: "Holding a cascade of jobs that keeps re-triggering itself."
    },
    %{
      env: nil,
      key: :kill_guard_mode,
      values: ~w(observe enforce),
      default: "observe",
      class: "safety",
      gates: "Guarding against jobs being killed outside governance."
    },
    %{
      env: nil,
      key: :override_guard_mode,
      values: ~w(observe enforce),
      default: "observe",
      class: "safety",
      gates: "Guarding the use of governance overrides."
    },
    %{
      env: nil,
      key: :grant_guard_mode,
      values: ~w(observe enforce),
      default: "observe",
      class: "safety",
      gates: "Guarding privilege grants against patterns that widen access unnoticed."
    },
    %{
      env: nil,
      key: :override_warrant_mode,
      values: ~w(observe enforce),
      default: "enforce",
      class: "safety",
      gates: "Requiring a warrant before a pipeline override takes effect."
    },
    %{
      env: "CRANE_ASKED_BEFORE_MODE",
      key: :asked_before_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "core",
      gates: "Recognising a question that was already asked and answered."
    },
    %{
      env: "CRANE_PLANE_MODE",
      key: :plane_mode,
      values: ~w(observe enforce),
      default: "observe",
      class: "core",
      gates: "Whether plane membership limits what an actor may do."
    },
    %{
      env: "CRANE_WORK_COMPLETE_REASK_SECONDS",
      key: :work_complete_reask_seconds,
      values: nil,
      default: "0",
      class: "core",
      gates: "Seconds before an unanswered work-completion vote is asked again (0 never)."
    },
    %{
      env: nil,
      key: :admission_mode,
      values: ~w(observe petition enact),
      default: "observe",
      class: "autonomy",
      gates: "Admitting a new actor to the roster."
    },
    %{
      env: nil,
      key: :spawn_proposal_mode,
      values: ~w(off observe propose),
      default: "observe",
      class: "autonomy",
      gates: "Proposing a new actor when a gap has no one to fill it."
    },
    %{
      env: nil,
      key: :spawn_builder_mode,
      values: ~w(mechanical llm),
      default: "mechanical",
      class: "autonomy",
      gates: "How a proposed actor's document is drafted."
    },
    %{
      env: nil,
      key: :roster_escalation_mode,
      values: ~w(enact off),
      default: "enact",
      class: "core",
      gates: "Widening a vote's electorate when too few voters answer."
    },
    %{
      env: nil,
      key: :workgroup_floor_mode,
      values: ~w(enforce off),
      default: "enforce",
      class: "core",
      gates: "Requiring a minimum number of capable actors in a workgroup."
    },
    %{
      env: nil,
      key: :work_complete_second_round_mode,
      values: ~w(enact off),
      default: "enact",
      class: "core",
      gates: "A second voting round on work completion when the first is inconclusive."
    },
    %{
      env: nil,
      key: :work_complete_deadlock_mode,
      values: nil,
      default: "close",
      class: "core",
      gates: "What happens to a work-completion vote that stays deadlocked."
    },
    %{
      env: nil,
      key: :needs_join_mode,
      values: ~w(enact observe),
      default: "enact",
      class: "core",
      gates: "Joining a job to an open need it answers."
    },
    %{
      env: nil,
      key: :petition_relay_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "core",
      gates: "Relaying open petitions to the operator."
    },
    %{
      env: nil,
      key: :petition_reminder_mode,
      values: ~w(enact observe off),
      default: "enact",
      class: "core",
      gates: "Reminding the operator of petitions still open."
    },
    %{
      env: nil,
      key: :standing_review_mode,
      values: ~w(observe enact off),
      default: "observe",
      class: "core",
      gates: "Reviewing standing mandates for continued need."
    },
    %{
      env: nil,
      key: :inquiry_mode,
      values: ~w(off observe enact),
      default: "enact",
      class: "core",
      gates: "Opening inquiries into disputed outcomes."
    },
    %{
      env: nil,
      key: :governance_perception_enabled,
      values: ~w(true false),
      default: "true",
      class: "core",
      gates: "Showing actors the governance items that concern them."
    },
    %{
      env: nil,
      key: :groups_enabled,
      values: ~w(true false),
      default: "false",
      class: "experimental",
      gates: "Self-organising actor groups."
    },
    # ── orchestration and the reasoning loop ──
    %{
      env: "CRANE_DISCOVER_MODE",
      key: :discover_mode,
      values: ~w(observe enact auto),
      default: "observe",
      class: "core",
      gates: "Discovering which actor should take a job."
    },
    %{
      env: "CRANE_DECOMPOSE_MODE",
      key: :decompose_mode,
      values: ~w(observe enact),
      default: "observe",
      class: "core",
      gates: "Splitting a large job into sub-jobs."
    },
    %{
      env: nil,
      key: :assignment_revision_mode,
      values: ~w(observe enact),
      default: "observe",
      class: "core",
      gates: "Revising a job's assignment when the assignee stalls."
    },
    %{
      env: nil,
      key: :delegate_async_mode,
      values: nil,
      default: "active",
      class: "core",
      gates: "Running delegated sub-jobs asynchronously."
    },
    %{
      env: nil,
      key: :record_room_mode,
      values: ~w(on off),
      default: "off",
      class: "experimental",
      gates: "Recording each routing step for later study."
    },
    %{
      env: nil,
      key: :progress_milestones_mode,
      values: ~w(observe live),
      default: "observe",
      class: "core",
      gates: "Forwarding progress milestones of long jobs to the requester."
    },
    %{
      env: "CRANE_HISTORY_VIEW",
      key: :history_view,
      values: ~w(drop ladder),
      default: "ladder",
      class: "core",
      gates: "How older steps of a long job are condensed in its prompt."
    },
    %{
      env: "CRANE_INVESTIGATION_ROUTE",
      key: :investigation_route,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Routing investigation-shaped requests to the investigation workflow."
    },
    %{
      env: "CRANE_ROUTING_MODE",
      key: :routing_mode,
      values: ~w(local_only hybrid remote_only both),
      default: "remote_only",
      class: "core",
      gates: "Which model backends a call may use."
    },
    %{
      env: "CRANE_ROUTING_PREFERENCE",
      key: :routing_preference,
      values: ~w(local remote neutral),
      default: "remote",
      class: "core",
      gates: "Which backend is preferred when both may serve a call."
    },
    %{
      env: "CRANE_TOOL_COMPLETION_ROUTE",
      key: :tool_completion_route,
      values: ~w(routed local),
      default: "routed",
      class: "core",
      gates: "Where tools that need a model completion send it."
    },
    %{
      env: "PHASE_LIVE",
      key: :phase_live_enabled,
      values: ~w(true false),
      default: "true",
      class: "core",
      gates: "Tracking each job's phase live."
    },
    %{
      env: "PHASE_SHADOW",
      key: :phase_shadow_enabled,
      values: ~w(true false),
      default: "false",
      class: "experimental",
      gates: "Logging a shadow phase classification next to the live one."
    },
    %{
      env: "PHASE_GRAMMAR",
      key: :phase_grammar_enabled,
      values: ~w(true false),
      default: "false",
      class: "experimental",
      gates: "Constraining step output with a phase grammar."
    },
    %{
      env: "CRANE_BYPASS_SEMANTIC_FALLBACK",
      key: :bypass_semantic_fallback,
      values: ~w(true false),
      default: "false",
      class: "experimental",
      gates:
        "Using a similarity check to decide whether an engineer-channel message is conversational enough to answer directly."
    },
    %{
      env: "CRANE_CARVE_INS",
      key: :carve_in_switches,
      values: nil,
      default: "",
      class: "experimental",
      gates: "Per-name on/off overrides for carve-ins (name=on|off list)."
    },
    # ── memory and reporting ──
    %{
      env: "CRANE_CONVERSATION_MEMORY",
      key: :conversation_memory,
      values: ~w(true false),
      default: "true",
      class: "core",
      gates: "Keeping per-sender chat transcripts and showing recent turns to the next job."
    },
    %{
      env: "CRANE_CONVERSATION_LEDGER",
      key: :conversation_ledger,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Recording each conversation's open items."
    },
    %{
      env: "CRANE_CONVERSATION_SEMANTIC_RECALL",
      key: :conversation_semantic_recall,
      values: ~w(true false),
      default: "false",
      class: "experimental",
      gates: "Recalling older conversation turns by similarity."
    },
    %{
      env: "CRANE_ACTOR_NOTEBOOK",
      key: :actor_notebook,
      values: ~w(true false),
      default: "true",
      class: "core",
      gates: "Each actor's notebook of open problems and notes."
    },
    %{
      env: "CRANE_ACTOR_BULLETIN",
      key: :actor_bulletin,
      values: ~w(true false),
      default: "true",
      class: "core",
      gates: "Each actor's bulletin board of messages from other actors."
    },
    %{
      env: "PRIORS",
      key: :priors,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Offering stored corrections and learned knowledge to each job."
    },
    %{
      env: "CRANE_DELIVERY_INSTRUCTIONS",
      key: :delivery_instructions,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Telling a job how its answer will be delivered."
    },
    %{
      env: "SOURCE_CHECK",
      key: :source_check,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Checking a report's claims against the sources it read."
    },
    %{
      env: "SOURCE_CHECK_WEB",
      key: :source_check_web,
      values: ~w(on off),
      default: "off",
      class: "experimental",
      gates: "Extending the source check to web pages."
    },
    %{
      env: "TEACHING_DRAW",
      key: :teaching_draw,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "The teaching draw: reading an operator message for teaching it carries."
    },
    %{
      env: "INLINE_ANNOTATION_MODE",
      key: :inline_annotation_mode,
      values: ~w(off shadow enact),
      default: "off",
      class: "experimental",
      gates: "Annotating tool results inline with their provenance."
    },
    %{
      env: "NUMBER_PROVENANCE_MODE",
      key: :number_provenance_mode,
      values: ~w(observe off),
      default: "observe",
      class: "core",
      gates: "Checking that numbers in a report come from something the job read."
    },
    %{
      env: "REFLEXION_SCOPE_FILTER",
      key: :reflexion_scope_filter,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Showing a job only the lessons within its scope."
    },
    %{
      env: "REFLEXION_RETRACTION_BAR",
      key: :reflexion_retraction_bar,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Keeping retracted lessons out of prompts."
    },
    %{
      env: "REFLEXION_QUOTED_REPORTS",
      key: :reflexion_quoted_reports,
      values: ~w(show hide),
      default: "hide",
      class: "core",
      gates: "Whether lessons that quote a past report verbatim are shown."
    },
    %{
      env: "REPORT_READOUT_SUPPORT",
      key: :report_readout_support,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Requiring a report's readouts to be supported by what the job saw."
    },
    %{
      env: "REPORT_REFUTATION_CHECK",
      key: :report_refutation_check,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Checking a report against evidence that refutes it."
    },
    %{
      env: "REPORT_EFFECT_LEADING_CLAIM",
      key: :report_effect_leading_claim,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Requiring a report to lead with what actually changed."
    },
    %{
      env: "REPORT_READING_BINDING",
      key: :report_reading_binding,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Binding each claim in a report to the reading it rests on."
    },
    %{
      env: "MODEL_TEXT_NOT_EVIDENCE",
      key: :model_text_not_evidence,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Refusing model-written text as evidence for a claim."
    },
    %{
      env: "READOUT_EVIDENCE",
      key: :readout_evidence,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Attaching evidence to readouts."
    },
    %{
      env: "LITERAL_SEGREGATION",
      key: :literal_segregation,
      values: ~w(on off),
      default: "on",
      class: "core",
      gates: "Keeping quoted literals apart from instructions in prompts."
    },
    # ── channels ──
    %{
      env: "CRANE_ENGINEER_ENABLED",
      key: :engineer_channel_enabled,
      values: ~w(true false),
      default: "false",
      class: "channel",
      gates: "The engineer channel: an authenticated HTTP channel for an external engineering agent."
    },
    %{
      env: "CRANE_ENGINEER_REACT_BYPASS",
      key: :engineer_react_bypass,
      values: ~w(true false),
      default: "false",
      class: "channel",
      gates:
        "Answering a conversational message on the engineer channel directly, without a full reasoning job."
    },
    %{
      env: "CRANE_MCP_ENABLED",
      key: :mcp_server_enabled,
      values: ~w(true false),
      default: "false",
      class: "channel",
      gates: "Exposing crane's tools to MCP clients."
    },
    %{
      env: "CRANE_TRACE_ENACT_CHANNELS",
      key: :trace_enact_channels,
      values: nil,
      default: "engineer if that channel is enabled, else empty",
      class: "channel",
      gates: "The channels on which a job may answer open needs."
    },
    %{
      env: "CRANE_TRACE_CLOSER_VIEW_CHANNELS",
      key: :trace_closer_view_channels,
      values: nil,
      default: "telegram_operator, plus engineer if enabled",
      class: "channel",
      gates: "The channels shown the closer's view of open needs."
    },
    %{
      env: "CRANE_STANDING_MEDIA_MODE",
      key: :standing_media_mode,
      values: ~w(on off),
      default: "on",
      class: "channel",
      gates: "Sending media to the chat-bot's standing destination."
    },
    %{
      env: "CRANE_TELEGRAM_BROKER_MANAGED",
      key: :telegram_broker_managed,
      values: ~w(true false),
      default: "false",
      class: "channel",
      gates: "Whether the chat-bot token is held by a secrets broker instead of the node."
    }
  ]

  @doc "The switch table, as written."
  @spec all() :: [map()]
  def all, do: @switches

  @doc "The allowed classes."
  @spec classes() :: [String.t()]
  def classes, do: @classes

  @doc "Every environment variable named in the table."
  @spec env_vars() :: [String.t()]
  def env_vars, do: @switches |> Enum.map(& &1.env) |> Enum.reject(&is_nil/1)

  @doc "The table with the value in force now added to each row, ready for JSON."
  @spec inventory() :: [map()]
  def inventory do
    Enum.map(@switches, fn s ->
      %{
        env: s.env,
        key: key_name(s.key),
        values: s.values,
        default: s.default,
        current: render(current(s)),
        class: s.class,
        gates: s.gates
      }
    end)
  end

  @doc "The value in force now for one row of the table."
  @spec current(map()) :: term()
  def current(%{key: nil, env: env, default: default}), do: System.get_env(env, default)
  def current(%{key: key}) when is_atom(key), do: Application.get_env(:crane, key)

  def current(%{key: [top | path]}) do
    Enum.reduce(path, Application.get_env(:crane, top), fn
      k, acc when is_list(acc) -> Keyword.get(acc, k)
      k, acc when is_map(acc) -> Map.get(acc, k)
      _k, _acc -> nil
    end)
  end

  @doc "The table as the markdown of `docs/SWITCHES.md`."
  @spec markdown() :: String.t()
  def markdown do
    sections =
      Enum.map_join(@classes, "\n", fn class ->
        rows =
          @switches
          |> Enum.filter(&(&1.class == class))
          |> Enum.map_join("\n", fn s ->
            "| #{cell(s.env)} | #{cell(key_name(s.key))} | #{cell(values_text(s.values))} | " <>
              "#{cell(s.default)} | #{cell(s.gates)} |"
          end)

        """
        ## #{class}

        | Environment variable | Application key | Values | Seed default | What it gates |
        |---|---|---|---|---|
        #{rows}
        """
      end)

    """
    # Switches

    Generated from `Crane.Switches` by `mix crane.switches.doc`; do not edit by hand.

    Every mode switch the node reads. The seed default is what a node does with no
    environment and no installer preset (the most conservative posture); the installer's
    `autonomy.preset` sets some of these explicitly. A running node serves the same table,
    with the value in force for each switch, at `GET /switches`.

    Switches without an environment variable are set in `config/config.exs`.

    #{sections}\
    """
  end

  defp key_name(nil), do: nil
  defp key_name(key) when is_atom(key), do: Atom.to_string(key)
  defp key_name(path) when is_list(path), do: Enum.map_join(path, ".", &to_string/1)

  defp values_text(nil), do: nil
  defp values_text(values), do: Enum.join(values, " / ")

  defp cell(nil), do: "-"
  defp cell(""), do: "*(empty)*"
  defp cell(text), do: text |> to_string() |> String.replace("|", "\\|")

  defp render(v) when is_boolean(v) or is_nil(v) or is_number(v) or is_binary(v), do: v
  defp render(v) when is_atom(v), do: Atom.to_string(v)

  defp render({h, m}) when is_integer(h) and is_integer(m),
    do: :io_lib.format("~2..0B:~2..0B", [h, m]) |> to_string()

  defp render(v) when is_list(v), do: Enum.map(v, &render/1)
  defp render(v) when is_map(v), do: Map.new(v, fn {k, val} -> {to_string(k), render(val)} end)
  defp render(v), do: inspect(v)
end
