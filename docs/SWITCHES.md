# Switches

Generated from `Crane.Switches` by `mix crane.switches.doc`; do not edit by hand.

Every mode switch the node reads. The seed default is what a node does with no
environment and no installer preset (the most conservative posture); the installer's
`autonomy.preset` sets some of these explicitly. A running node serves the same table,
with the value in force for each switch, at `GET /switches`.

Switches without an environment variable are set in `config/config.exs`.

## core

| Environment variable | Application key | Values | Seed default | What it gates |
|---|---|---|---|---|
| CRANE_MEMORY_LESSONS | memory_lessons | on / off | on | Whether a lesson is extracted after each job and relevant lessons are shown to later jobs. |
| CRANE_WAKE_MODE | wake_mode | observe / enact / off | enact | Whether an idle actor is woken to cast its vote. |
| CRANE_ASKED_BEFORE_MODE | asked_before_mode | observe / enact / off | observe | Recognising a question that was already asked and answered. |
| CRANE_PLANE_MODE | plane_mode | observe / enforce | observe | Whether plane membership limits what an actor may do. |
| CRANE_WORK_COMPLETE_REASK_SECONDS | work_complete_reask_seconds | - | 0 | Seconds before an unanswered work-completion vote is asked again (0 never). |
| - | roster_escalation_mode | enact / off | enact | Widening a vote's electorate when too few voters answer. |
| - | workgroup_floor_mode | enforce / off | enforce | Requiring a minimum number of capable actors in a workgroup. |
| - | work_complete_second_round_mode | enact / off | enact | A second voting round on work completion when the first is inconclusive. |
| - | work_complete_deadlock_mode | - | close | What happens to a work-completion vote that stays deadlocked. |
| - | needs_join_mode | enact / observe | enact | Joining a job to an open need it answers. |
| - | petition_relay_mode | enact / observe / off | enact | Relaying open petitions to the operator. |
| - | petition_reminder_mode | enact / observe / off | enact | Reminding the operator of petitions still open. |
| - | standing_review_mode | observe / enact / off | observe | Reviewing standing mandates for continued need. |
| - | inquiry_mode | off / observe / enact | enact | Opening inquiries into disputed outcomes. |
| - | governance_perception_enabled | true / false | true | Showing actors the governance items that concern them. |
| CRANE_DISCOVER_MODE | discover_mode | observe / enact / auto | observe | Discovering which actor should take a job. |
| CRANE_DECOMPOSE_MODE | decompose_mode | observe / enact | observe | Splitting a large job into sub-jobs. |
| - | assignment_revision_mode | observe / enact | observe | Revising a job's assignment when the assignee stalls. |
| - | delegate_async_mode | - | active | Running delegated sub-jobs asynchronously. |
| - | progress_milestones_mode | observe / live | observe | Forwarding progress milestones of long jobs to the requester. |
| CRANE_HISTORY_VIEW | history_view | drop / ladder | ladder | How older steps of a long job are condensed in its prompt. |
| CRANE_INVESTIGATION_ROUTE | investigation_route | on / off | on | Routing investigation-shaped requests to the investigation workflow. |
| CRANE_ROUTING_MODE | routing_mode | local_only / hybrid / remote_only / both | remote_only | Which model backends a call may use. |
| CRANE_ROUTING_PREFERENCE | routing_preference | local / remote / neutral | remote | Which backend is preferred when both may serve a call. |
| CRANE_TOOL_COMPLETION_ROUTE | tool_completion_route | routed / local | routed | Where tools that need a model completion send it. |
| PHASE_LIVE | phase_live_enabled | true / false | true | Tracking each job's phase live. |
| CRANE_CONVERSATION_MEMORY | conversation_memory | true / false | true | Keeping per-sender chat transcripts and showing recent turns to the next job. |
| CRANE_CONVERSATION_LEDGER | conversation_ledger | on / off | on | Recording each conversation's open items. |
| CRANE_ACTOR_NOTEBOOK | actor_notebook | true / false | true | Each actor's notebook of open problems and notes. |
| CRANE_ACTOR_BULLETIN | actor_bulletin | true / false | true | Each actor's bulletin board of messages from other actors. |
| PRIORS | priors | on / off | on | Offering stored corrections and learned knowledge to each job. |
| CRANE_DELIVERY_INSTRUCTIONS | delivery_instructions | on / off | on | Telling a job how its answer will be delivered. |
| SOURCE_CHECK | source_check | on / off | on | Checking a report's claims against the sources it read. |
| TEACHING_DRAW | teaching_draw | on / off | on | The teaching draw: reading an operator message for teaching it carries. |
| NUMBER_PROVENANCE_MODE | number_provenance_mode | observe / off | observe | Checking that numbers in a report come from something the job read. |
| REFLEXION_SCOPE_FILTER | reflexion_scope_filter | on / off | on | Showing a job only the lessons within its scope. |
| REFLEXION_RETRACTION_BAR | reflexion_retraction_bar | on / off | on | Keeping retracted lessons out of prompts. |
| REFLEXION_QUOTED_REPORTS | reflexion_quoted_reports | show / hide | hide | Whether lessons that quote a past report verbatim are shown. |
| REPORT_READOUT_SUPPORT | report_readout_support | on / off | on | Requiring a report's readouts to be supported by what the job saw. |
| REPORT_REFUTATION_CHECK | report_refutation_check | on / off | on | Checking a report against evidence that refutes it. |
| REPORT_EFFECT_LEADING_CLAIM | report_effect_leading_claim | on / off | on | Requiring a report to lead with what actually changed. |
| REPORT_READING_BINDING | report_reading_binding | on / off | on | Binding each claim in a report to the reading it rests on. |
| MODEL_TEXT_NOT_EVIDENCE | model_text_not_evidence | on / off | on | Refusing model-written text as evidence for a claim. |
| READOUT_EVIDENCE | readout_evidence | on / off | on | Attaching evidence to readouts. |
| LITERAL_SEGREGATION | literal_segregation | on / off | on | Keeping quoted literals apart from instructions in prompts. |

## autonomy

| Environment variable | Application key | Values | Seed default | What it gates |
|---|---|---|---|---|
| CRANE_CURIOSITY_MODE | curiosity_loop_mode | active / observe / off | observe | The self-investigation loop and its event trigger: active dispatches investigation jobs (in two windows a day), observe records what it would dispatch, off does neither. |
| CRANE_EVOLUTION_MODE | evolution_mode | enact / observe / off | observe | Whether a self-change that passed its door is carried out (enact) or only recorded (observe). |
| CRANE_EVOLUTION_DOORS_OBSERVE | evolution_doors | script / soul / role / form / experiment / code / spawn / close | *(empty)* | Doors held to record-only while the evolution mode is enact (comma-separated). |
| CRANE_TRACE_ACTIVATION_KINDS | trace_activation_kinds | - | *(empty)* | Which kinds of open need wake an actor to answer it (all, or a comma-separated list of trace kinds); empty wakes none. |
| CRANE_TRACE_TRIAGE_ANIMATION | trace_triage_animation | enact / observe | observe | Whether a capability gap launches a triage job. |
| CRANE_TRACE_ENACT_SEARCH_TIERS | trace_enact_search_tiers | true / false | false | Whether a need may wake an actor found by search, not only one that declared interest. |
| CRANE_GAP_NOTICE_MODE | gap_notice_mode | observe / enact / off | observe | Whether a detected capability gap becomes an open need. |
| CRANE_AUDIT_FOLLOWUP_MODE | audit_followup_mode | observe / enact / off | observe | Whether the audit committee's recommendations become open needs. |
| CRANE_SPAWN_TRIAGE_MODE | spawn_triage_mode | observe / enact / off | observe | Whether capability gaps are triaged by the triage actor. |
| CRANE_DENIAL_RECURRENCE | denial_recurrence_mode | observe / enact / off | observe | Whether a permission denial that keeps recurring is raised as a need. |
| CRANE_CODE_JUDGE_MODE | code_judge_mode | enact / observe / off | off | Whether a judge job is run for each filed code proposal. |
| CRANE_EVOLUTION_REPORT_NOTICE | evolution_report_notice | board_and_operator / board / off | board | Where the evolution report is announced. |
| CRANE_TRACE_MODE | trace_mode | observe / enact / off | observe | Whether open needs (traces) are recorded; the activation switches above decide who acts on them. |
| CRANE_GAP_NOTICE_BUILDERS | gap_notice_builders | true / false | true | Whether gap needs are also offered to builder actors. |
| CRANE_AUDIT_FOLLOWUP_BUILD_NEED | audit_followup_build_need | trace / off | trace | Whether an audit recommendation that needs building is posted as a build need. |
| CRANE_SPAWN_TRIAGE_NAMING_ROUTE | spawn_triage_naming_route | enact / off | enact | Whether spawn triage may name a new actor through the naming route. |
| CRANE_SELF_IMPROVEMENT_PLANE | plane_seed_bindings | - | bootstrap,critic,doubt,analyst,researcher,security-reviewer,grilling | The actors bound to the self-improvement plane at boot (empty binds none). |
| CRANE_CURIOSITY_WINDOW_SLOTS | curiosity_window_slots_utc | - | 00:00,12:00 | The UTC clock times of the curiosity loop's dispatch windows (HH:MM list, or off). |
| - | curiosity_shadow_grade_mode | on / off | on | Grading each curiosity dispatch's trigger after the fact. |
| - | curiosity_review_writeback_mode | enact / observe / off | enact | Writing a curiosity review's outcome back to the topic queue. |
| - | experiment_mode | on / off | on | Running governed experiments. |
| - | memory_reconciler_mode | enact / observe / off | enact | The daily pass that reconciles actor notebooks with the lesson store. |
| - | self_knowledge_drift_mode | enact / observe / off | enact | Noticing at boot what changed in the node's own code since the last boot. |
| - | notebook_staleness_mode | enact / observe / off | enact | Marking notebook entries that have gone stale. |
| - | notebook_contradiction_mode | enact / observe / off | enact | Flagging notebook entries that contradict each other. |
| - | reflexion_contradiction_mode | enact / observe / off | observe | Flagging stored lessons that contradict each other. |
| - | reflexion_bridge_mode | propose / observe / off | observe | Proposing soul changes from recurring lessons. |
| - | sweep_escalation_closer_mode | enact / observe / off | enact | Closing improvement-sweep escalations that went unanswered past their grace period. |
| - | soul_upstream_sync_mode | enact / observe / off | enact | Syncing enacted soul changes back to the baked actor documents' upstream copy. |
| - | code_reader_draw_mode | enact / observe / off | enact | Drawing reader actors to review a code proposal. |
| - | admission_mode | observe / petition / enact | observe | Admitting a new actor to the roster. |
| - | spawn_proposal_mode | off / observe / propose | observe | Proposing a new actor when a gap has no one to fill it. |
| - | spawn_builder_mode | mechanical / llm | mechanical | How a proposed actor's document is drafted. |

## safety

| Environment variable | Application key | Values | Seed default | What it gates |
|---|---|---|---|---|
| CRANE_AUDITOR_SCHEDULE | auditor_scheduler | on / off | on | Whether the audit committee convenes itself for the daily docket review and the weekly review; off leaves operator-called and emergency audits working. |
| CRANE_SANDBOX_REQUIRE_FENCE | sandbox_require_fence | true / false | true | Whether code_act refuses to run when the kernel fence (Landlock) is unavailable; false runs unfenced and marks every result so. |
| CRANE_COST_LEDGER_MODE | cost_ledger.mode | observe / alert / enforce | enforce | The spending caps: enforce refuses calls over a cap, alert only warns, observe only records. |
| CRANE_GRAPH_PATCH_MODE | graph_patch_mode | observe / enforce | enforce | Whether changes to the permission graph must pass their governance check. |
| CRANE_CODE_LADDER | code_ladder | - | r1..r4 mentored | How much autonomy each rung of the code-change ladder has. |
| CRANE_CODEACT_ENABLED | codeact_enabled | true / false | false | Whether the code_act tool (model-written Python in a sandbox) is available at all. |
| CRANE_CODEACT_ACTORS | codeact_allowed_actors | - | *(empty)* | The actors allowed to call code_act (comma-separated, or all). |
| CRANE_CODEACT_CAPS | codeact_capabilities | subprocess / network | *(empty)* | Extra capabilities code_act may grant: starting processes, opening network connections. |
| CRANE_TRUSTED_ORIGIN_CIDRS | - | - | 127.0.0.0/8 | The networks the HTTP API answers (comma-separated CIDRs); an explicitly empty value turns the check off. |
| LLM_BUDGET_ENFORCE | llm_budget_enforce | true / false | false | Whether the call-count breaker refuses calls once tripped. |
| LLM_BUDGET_AUTOARM | llm_budget_autoarm | true / false | false | Arming the local-model call-count breaker automatically. |
| VENDOR_BUDGET_AUTOARM | vendor_budget_autoarm | true / false | false | Arming the provider call-count breaker automatically. |
| - | cascade_guard_mode | observe / enforce | enforce | Holding a cascade of jobs that keeps re-triggering itself. |
| - | kill_guard_mode | observe / enforce | observe | Guarding against jobs being killed outside governance. |
| - | override_guard_mode | observe / enforce | observe | Guarding the use of governance overrides. |
| - | grant_guard_mode | observe / enforce | observe | Guarding privilege grants against patterns that widen access unnoticed. |
| - | override_warrant_mode | observe / enforce | enforce | Requiring a warrant before a pipeline override takes effect. |

## channel

| Environment variable | Application key | Values | Seed default | What it gates |
|---|---|---|---|---|
| CRANE_ENGINEER_ENABLED | engineer_channel_enabled | true / false | false | The engineer channel: an authenticated HTTP channel for an external engineering agent. |
| CRANE_ENGINEER_REACT_BYPASS | engineer_react_bypass | true / false | false | Answering a conversational message on the engineer channel directly, without a full reasoning job. |
| CRANE_MCP_ENABLED | mcp_server_enabled | true / false | false | Exposing crane's tools to MCP clients. |
| CRANE_TRACE_ENACT_CHANNELS | trace_enact_channels | - | engineer if that channel is enabled, else empty | The channels on which a job may answer open needs. |
| CRANE_TRACE_CLOSER_VIEW_CHANNELS | trace_closer_view_channels | - | telegram_operator, plus engineer if enabled | The channels shown the closer's view of open needs. |
| CRANE_STANDING_MEDIA_MODE | standing_media_mode | on / off | on | Sending media to the chat-bot's standing destination. |
| CRANE_TELEGRAM_BROKER_MANAGED | telegram_broker_managed | true / false | false | Whether the chat-bot token is held by a secrets broker instead of the node. |

## experimental

| Environment variable | Application key | Values | Seed default | What it gates |
|---|---|---|---|---|
| CRANE_ORCHESTRATOR_WATCH_MODE | orchestrator_watch_mode | off / observe | off | The periodic watch seat that reads the orchestrator's activity and records what it would do (it has no lever). |
| CRANE_REQUEST_HISTORY_MODE | request_history_mode | observe / off | off | A "how this went before" note for recurring requests. |
| CRANE_ROUTINE_SHAPES_MODE | routine_shapes_mode | observe / off | observe | Recording the recurring shapes of requests. |
| CRANE_ROUTINE_PROFILE_MODE | routine_profile_mode | observe / off | observe | Profiling routine requests for prefetching. |
| CRANE_ROUTINE_TIER_AUDIT_MODE | routine_tier_audit_mode | observe / off | observe | Sampling routine work on a cheaper model tier for audit. |
| CRANE_ORCHESTRATOR_WATCH_RECRUIT | orchestrator_watch_recruit | trace / observe | trace | How the watch seat asks for help when it is on: by posting a need, or only recording. |
| - | liquidity_pool_mode | observe / enact / off | observe | The improvement liquidity pool that funds actors from retroactive grants. |
| - | credibility_replay_mode | observe / enact / off | observe | Replaying past outcomes to recompute actor credibility. |
| - | code_reader_battery_mode | off / observe / enact | observe | Running the reader battery over code proposals. |
| FIX_MEMORY_MODE | fix_memory_mode | off / observe / enact | observe | Remembering fixes that worked and offering them to similar later failures. |
| REFLEXION_HOLDOUT_PERCENT | reflexion_holdout_percent | - | 0 | The share of jobs (0-100) that run without lessons, to measure whether lessons help. |
| - | groups_enabled | true / false | false | Self-organising actor groups. |
| - | record_room_mode | on / off | off | Recording each routing step for later study. |
| PHASE_SHADOW | phase_shadow_enabled | true / false | false | Logging a shadow phase classification next to the live one. |
| PHASE_GRAMMAR | phase_grammar_enabled | true / false | false | Constraining step output with a phase grammar. |
| CRANE_BYPASS_SEMANTIC_FALLBACK | bypass_semantic_fallback | true / false | false | Using a similarity check to decide whether an engineer-channel message is conversational enough to answer directly. |
| CRANE_CARVE_INS | carve_in_switches | - | *(empty)* | Per-name on/off overrides for carve-ins (name=on\|off list). |
| CRANE_CONVERSATION_SEMANTIC_RECALL | conversation_semantic_recall | true / false | false | Recalling older conversation turns by similarity. |
| SOURCE_CHECK_WEB | source_check_web | on / off | off | Extending the source check to web pages. |
| INLINE_ANNOTATION_MODE | inline_annotation_mode | off / shadow / enact | off | Annotating tool results inline with their provenance. |
