# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tool.ReachAudit do
  @moduledoc """
  Audits which capabilities a module can reach. It holds a table that maps calls, keyed by
  module and function, to capability categories such as process execution, code evaluation,
  filesystem writes, network egress, data store access, and governance actions. Calls that
  carry no capability are marked nil. An observation of a module lists the capabilities it
  reaches, the calls that have no mapping, and capabilities inherited through the modules it
  calls.
  - primitives/0 returns the capability table.
  - observe/2 builds the observation for a module.
  - audit/1 reports on a module's reach.
  - clean?/1 is a predicate over a module.
  - classify/2 maps one module and function to a capability category.
  """

  alias Crane.Tool.Manifest

  @type observation :: %{
          reach: [atom()],
          calls: [{module(), atom()}],
          inherited: [{module(), [atom()]}],
          unmapped: [{module(), atom()}]
        }
  @primitives %{
    System => %{
      :cmd => :process_exec,
      :shell => :process_exec,
      :find_executable => nil,
      :get_env => nil,
      :monotonic_time => nil,
      :system_time => nil,
      :os_time => nil,
      :unique_integer => nil
    },
    :os => %{:cmd => :process_exec, :* => nil},
    Port => %{:open => :process_exec, :* => nil},
    :erlang => %{:open_port => :process_exec, :* => nil},
    Code => %{
      :eval_string => :code_exec,
      :eval_quoted => :code_exec,
      :compile_string => :code_exec,
      :eval_file => :code_exec,
      :require_file => :code_exec,
      :compile_file => :code_exec,
      :compile_quoted => :code_exec,
      :eval_quoted_with_env => :code_exec,
      :load_file => :code_exec,
      :* => nil
    },
    Crane.CodeactRunner => %{:* => :code_exec},
    Crane.Permissions.Workspace => %{:write_new => :filesystem_write_scoped, :* => nil},
    Crane.Permissions.WriteScopes => %{:* => nil},
    Crane.SourceIndex => %{:* => nil},
    Crane.Scripts => %{:publish => :script_publish, :* => nil},
    Crane.ScriptRunner => %{:run => :script_exec_sandboxed, :* => nil},
    Crane.Governance.CodeProposal => %{
      :propose => :code_change_proposal,
      :petition => :governance_petition,
      :ratify => :governance,
      :reject => :governance,
      :applied => :governance,
      :review => :code_review,
      :* => nil
    },
    Crane.Code.Builder => %{:build => :code_build, :* => nil},
    Crane.Tool.ActorGate => %{:* => nil},
    Crane.Code.Policy => %{:report => :source_read, :* => nil},
    Crane.Code.Gates => %{:report => :source_read, :* => nil},
    Crane.Code.Ladder => %{:* => nil},
    Crane.Code.Source => %{:* => :source_read},
    Crane.DataStore => %{
      :database_configured? => nil,
      :available? => nil,
      :unavailable_message => nil,
      :max_stores => nil,
      :store_souls => :registry_read,
      :list => :registry_read,
      :describe => :data_store_read,
      :query => :data_store_read,
      :insert => :data_store_write,
      :update => :data_store_write,
      :delete => :data_store_write,
      :create => :data_store_ddl,
      :drop => :data_store_ddl,
      :create_table => :data_store_ddl,
      :alter_table => :data_store_ddl,
      :drop_table => :data_store_ddl,
      :* => :data_store_ddl
    },
    Crane.DataStore.Access => %{
      :kind => nil,
      :orchestrator => nil,
      :operator_channels => nil,
      :owners => nil,
      :grants => nil,
      :open_read? => nil,
      :operator? => nil,
      :level => nil,
      :standing_from_meta => nil,
      :operator_meta? => nil,
      :lineage_scope => nil,
      :policy => :registry_read,
      :drives => nil,
      :stances => nil,
      :orchestrator_stance => :registry_read,
      :authorize => :data_store_read,
      :describe_access => :data_store_read,
      :open_petitions => :data_store_read,
      :grant => :data_store_ddl,
      :revoke => :data_store_ddl,
      :set_open_read => :data_store_ddl,
      :request => :data_store_access_request,
      :* => :governance
    },
    Crane.JobIdentity => %{:resolve => nil},
    Crane.DataRepo => %{:* => :data_store_ddl},
    Crane.DataStore.Server => %{:* => :data_store_ddl},
    Crane.DataStore.Bootstrap => %{:* => :data_store_ddl},
    Crane.DataStore.Spec => %{:* => nil},
    Crane.DataStore.SQL => %{:* => nil},
    Crane.DataStore.Soul => %{:* => nil},
    :httpc => %{:request => :network_egress, :* => nil},
    :inets => %{:* => nil},
    :gen_tcp => %{:* => :network_egress},
    :ssl => %{
      :format_error => nil,
      :cipher_suites => nil,
      :versions => nil,
      :* => :network_egress
    },
    :gen_udp => %{:* => :network_egress},
    Req => %{:* => :network_egress},
    Finch => %{:* => :network_egress},
    Crane.BinaryDetach => %{:* => nil},
    Crane.Jobs.DoneStatus => %{:claims_completion? => nil, :unstated => nil, :normalize => nil},
    Crane.Jobs.EffectLedger => %{:fingerprint_inputs => nil, :fingerprint => nil},
    Crane.Jobs.ReportCheck => %{:effects => nil, :unrecovered_failures => nil},
    Crane.Jobs.RecordHint => %{:tries => nil},
    Crane.Runtime.SpawnFailure => %{:* => nil},
    Crane.Runtime.Hardening => %{:fence_path => nil},
    Crane.Connectors.ErrorLog => %{
      :record => :eventlog_append,
      :decide => :eventlog_append,
      :* => nil
    },
    Crane.ClarificationRouter => %{:resolve => :delegation, :* => nil},
    Crane.Needs => %{
      :resolve => :eventlog_append,
      :reached_shadow => :eventlog_append,
      :render => nil,
      :question_in => nil,
      :escalate_sentence => nil
    },
    Crane.Trace => %{
      :open => :eventlog_append,
      :close_by => :eventlog_append,
      :release => :eventlog_append,
      :attempted => :eventlog_append,
      :claim => :eventlog_append,
      :release_claim => :eventlog_append,
      :* => nil
    },
    Crane.Workshop => %{
      :convene => :board_write,
      :get => nil,
      :all => nil,
      :for_trace => nil,
      :list_open => nil,
      :running_count => nil,
      :params => nil,
      :clip => nil,
      :short => nil,
      :proposal => nil,
      :proposal_by => nil,
      :reviewable => nil,
      :reviewer? => nil,
      :adversary_of => nil,
      :invited_ids => nil,
      :member_ids => nil,
      :tally => nil,
      :signers => nil,
      :check_act => nil,
      :validate_product => nil,
      :flawed_note_min => nil,
      :reasoned? => nil,
      :* => :board_write
    },
    Crane.Workshop.Server => %{:act => :eventlog_append, :whereis => nil, :* => :board_write},
    Crane.Orchestrator.CapabilityRouting => %{:resolve => nil, :kind_of => nil},
    Crane.Needs.SpawnPolicy => %{
      :note_gap => nil,
      :assess => nil,
      :capability_stream => nil,
      :on_file => nil,
      :relation => nil,
      :min_distinct_jobs => nil,
      :window_hours => nil
    },
    Crane.Needs.GapName => %{:* => nil},
    Crane.Evolution.Ledger => %{
      :propose => :governance_petition,
      :get => nil,
      :list => nil,
      :for_trace => nil,
      :for_workshop => nil,
      :* => :governance
    },
    Crane.Evolution.Door => %{:* => nil},
    Crane.Trace.FrameGrants => %{:* => nil},
    Crane.InquiryServer => %{
      :ask => :board_write,
      :answer => :eventlog_append,
      :decline => :eventlog_append,
      :get => nil,
      :inbox => nil,
      :asked_by => nil,
      :await => nil,
      :max_open => nil,
      :* => :board_write
    },
    Crane.Inquiry => %{:* => nil},
    Crane.Governance.SpawnProposal => %{
      :propose => :governance_petition,
      :propose_soul => :governance_petition,
      :questionnaire => nil,
      :from_soul => nil,
      :soul_id => nil,
      :admission_deferred? => :governance_read,
      :builder => nil,
      :builder_actor => nil,
      :* => :governance
    },
    Crane.Jobs.Obligations => %{
      :outstanding => nil,
      :outstanding_for => nil,
      :render_outstanding => nil,
      :root_for => nil
    },
    File => %{
      :read => :filesystem_read,
      :read! => :filesystem_read,
      :exists? => :filesystem_read,
      :stat => :filesystem_read,
      :stat! => :filesystem_read,
      :lstat => :filesystem_read,
      :ls => :filesystem_read,
      :ls! => :filesystem_read,
      :dir? => :filesystem_read,
      :regular? => :filesystem_read,
      :stream! => :filesystem_read,
      :cwd => nil,
      :cwd! => nil,
      :close => nil,
      :* => :filesystem_write
    },
    :file => %{
      :read_file => :filesystem_read,
      :read_file_info => :filesystem_read,
      :read_link => :filesystem_read,
      :read_link_info => :filesystem_read,
      :list_dir => :filesystem_read,
      :list_dir_all => :filesystem_read,
      :consult => :filesystem_read,
      :read => :filesystem_read,
      :pread => :filesystem_read,
      :get_cwd => nil,
      :close => nil,
      :format_error => nil,
      :native_name_encoding => nil,
      :* => :filesystem_write
    },
    Path => %{:* => nil},
    :code => %{:priv_dir => nil, :ensure_loaded? => nil, :which => nil},
    Crane.SecretsBroker => %{:* => :vendor_egress},
    Crane.Vendor.Usage => %{:* => nil},
    Crane.Vendor.Profiles => %{:* => nil},
    Crane.Vendor.PriceBook => %{
      :configure => :breaker_control,
      :reload => :breaker_control,
      :reset => :breaker_control,
      :* => nil
    },
    Crane.Vendor.ModelRegistry => %{:* => nil},
    Crane.Vendor.ModelTiers => %{:* => nil},
    Crane.Vendor.StructuredOutput => %{:* => nil},
    Crane.Vendor.Catalog => %{
      :refresh => :vendor_egress,
      :refresh_all => :vendor_egress,
      :* => nil
    },
    Crane.Vendor.CostGate => %{:* => nil},
    Crane.Vendor.Wire => %{:* => nil},
    Crane.Vendor.ReasoningLoop => %{:* => nil},
    Crane.Vendor.SpendCap => %{:reset => :breaker_control, :* => nil},
    Crane.Vendor.TierGrant => %{
      :note_escalated => :eventlog_append,
      :note_unavailable => :eventlog_append,
      :open => :governance,
      :close => :governance,
      :* => nil
    },
    Crane.Vendor.ProfileGrant => %{
      :require => :eventlog_append,
      :note_fallback => :eventlog_append,
      :steer => :eventlog_append,
      :open => :governance,
      :close => :governance,
      :* => nil
    },
    Crane.VendorBudget => %{:* => :vendor_egress},
    Crane.VendorBudget.CallClass => %{:* => nil},
    Crane.Jobs.Instructions => %{:carry_for_child => nil},
    Crane.Tool.Concurrency => %{:* => nil},
    Crane.LlmAdapter => %{:* => :llm_local},
    Crane.LocalBackends => %{:* => :llm_local},
    Crane.ToolCompletion => %{:route => nil, :* => :llm_routed},
    Crane.RoutedCompletion => %{:decode_object => nil, :* => :llm_routed},
    Crane.Routing => %{:set_preference => :routing_mode, :reset => :routing_mode, :* => nil},
    Crane.Routing.Criticality => %{:job_profile => :eventlog_append, :* => nil},
    Crane.Routing.RecordStep => %{:* => nil},
    Crane.Code.Readers => %{weights: nil},
    Crane.ModelProfile => %{:* => nil},
    Crane.Vision => %{
      :classify_artifact => nil,
      :image_extensions => nil,
      :profiles => nil,
      :available => :network_egress,
      :resolve => :network_egress,
      :* => :vendor_egress
    },
    Crane.LlmPrompt => %{:* => nil},
    Crane.JobQueue => %{:enqueue => :delegation, :kill_job => :job_preempt, :* => nil},
    Crane.JobWorker => %{:resume_parked => :delegation},
    Crane.WorkRegistry => %{:lineage_of => nil, :all => nil},
    Crane.WorkIdentity => %{:handles => nil},
    Crane.CascadeLedger => %{
      :check_spawn => nil,
      :reanimation_count => nil,
      :reanimation_limit => nil,
      :status => nil,
      :goal_hash => nil,
      :* => :eventlog_append
    },
    Crane.Governance.CascadeGuard => %{
      :note_signal => :eventlog_append,
      :note_enqueue => :eventlog_append,
      :status => nil,
      :* => :governance
    },
    Crane.ToolRunner => %{:* => nil},
    Crane.SoulUpstream => %{
      :adopt => :soul_adoption,
      :reviewed_drops => :registry_read,
      :stage => :soul_mutation,
      :ingest => :soul_mutation,
      :ingest_baked => :soul_mutation,
      :tick => :soul_mutation,
      :* => :registry_read
    },
    Crane.ExpertiseDirectoryServer => %{
      :actors_root => nil,
      :create_actor => :actor_spawn,
      :governance_update => :soul_mutation,
      :update => :soul_mutation,
      :register => :soul_mutation,
      :deregister => :soul_mutation,
      :governance_assign_tutor => :soul_mutation,
      :assign_tutor => :soul_mutation,
      :release_tutor => :soul_mutation,
      :propose_connection => :soul_mutation,
      :accept_connection => :soul_mutation,
      :decline_connection => :soul_mutation,
      :revoke_connection => :soul_mutation,
      :withdraw_connection => :soul_mutation,
      :drop_connections_to => :soul_mutation,
      :suppress_edge => :soul_mutation,
      :lift_edge_suppression => :soul_mutation,
      :mark_initiative_enacted => :soul_mutation,
      :reload_directory => :soul_mutation,
      :record_outcome => :eventlog_append,
      :record_interaction => :eventlog_append,
      :* => :registry_read
    },
    Crane.Discovery => %{:* => :registry_read},
    Crane.Discovery.Fit => %{:* => nil},
    Crane.Naming => %{:* => nil},
    Crane.Naming.ToolNames => %{:* => :registry_read},
    Crane.Naming.Actors => %{:* => :registry_read},
    Crane.Discovery.Corpus => %{:template_needs => nil},
    Crane.Discovery.Habit => %{:standing_days => nil, :window_days => nil},
    Crane.Introspection => %{:* => :runtime_state_read},
    Crane.Introspectable => %{:* => nil},
    Crane.SkillForge => %{
      :section_text => nil,
      :plain_section_text => nil,
      :section_sha => nil,
      :section_entries => nil,
      :merge_records => nil,
      :local_merges_path => nil,
      :local_merges => :registry_read,
      :* => :skill_mutation
    },
    Crane.SkillGuard => %{:* => nil},
    Crane.SourceCitation => %{:* => nil},
    Crane.Governance.SoulPatch => %{
      :arbiter_for => :registry_read,
      :delete_branch => :skill_mutation,
      :merge_refused_source_id => nil,
      :backstop_source_id => nil,
      :operator_routing_attrs => nil,
      :* => :soul_mutation
    },
    Crane.Governance.SoulPatch.Facts => %{
      :resolve_evidence => :job_record_read,
      :served => :filesystem_read,
      :* => nil
    },
    Crane.GlobalSoul => %{
      :body => nil,
      :head => nil,
      :sections => nil,
      :proposals => nil,
      :proposal => nil,
      :action => nil,
      :plane_id => nil,
      :stream => nil,
      :root => nil,
      :default_roots => nil,
      :baked_path => nil,
      :sha => nil,
      :split => nil,
      :section_headers => nil,
      :replace_section => nil,
      :plane_min_roster => nil,
      :global_min_roster => nil,
      :propose => :governance_petition,
      :* => :soul_mutation
    },
    Crane.Governance.GraphPatch => %{:propose => :governance_petition, :* => :governance},
    Crane.Governance.Admission => %{
      :request => :governance_petition,
      :petition => :governance_petition,
      :standing => :governance_read,
      :open_admission => :governance_read,
      :self_dealing? => nil,
      :action => nil,
      :mode => nil,
      :door_line => nil,
      :* => :governance
    },
    Crane.Governance.VoteContext => %{:* => nil},
    Crane.Jobs.ReadCoverage => %{:* => nil},
    Crane.Jobs.AsOf => %{:* => nil},
    Crane.Governance.PipelineServer => %{
      :get => :governance_read,
      :broadcast => :governance_read,
      :list => :governance_read,
      :resolve => :governance_read,
      :* => :governance
    },
    Crane.Governance.Pipeline => %{:* => nil},
    Crane.Governance.CouncilServer => %{
      :topics => :governance_read,
      :tally => :governance_read,
      :position_of => :governance_read,
      :scopes => :governance_read,
      :actor_loads => :governance_read,
      :topic_activity => :governance_read,
      :similar_topics => :governance_read,
      :* => :governance
    },
    Crane.Governance.Council => %{:* => nil},
    Crane.Governance.OpinionServer => %{
      :for_subject => :governance_read,
      :by_actor => :governance_read,
      :subjects => :governance_read,
      :discussion_summary => :governance_read,
      :* => :governance
    },
    Crane.Governance.Opinions => %{:* => nil},
    Crane.Governance.Ledger => %{:* => :governance},
    Crane.Governance.Protected => %{
      :channel? => nil,
      :channels => nil,
      :principal? => nil,
      :principals => nil,
      :attrs? => nil,
      :floor => nil,
      :* => :eventlog_append
    },
    Crane.Governance.Decision => %{:* => nil},
    Crane.Governance.GroupLeadership => %{:* => :governance},
    Crane.Governance.WorkCompletion => %{:* => :governance},
    Crane.Governance.PermissionTable => %{:* => nil},
    Crane.Governance.Electorate => %{:* => nil},
    Crane.Governance.Perception => %{:* => nil},
    Crane.GroupsServer => %{
      :member_ids => nil,
      :list => nil,
      :groups_of => nil,
      :get => nil,
      :* => :governance
    },
    Crane.Groups => %{
      :form => :governance,
      :join => :governance,
      :leave => :governance,
      :* => nil
    },
    Crane.Mandate.Petition => %{:* => :governance_petition},
    Crane.Mandate.OperatorSignoff => %{:* => :governance_operator_signoff},
    Crane.Mandate.Proposal => %{:* => nil},
    Crane.Mandate.Provenance => %{:* => nil},
    Crane.Auditor.Call => %{
      :open_call => :governance_read,
      :kind => nil,
      :* => :governance_petition
    },
    Crane.Auditor.Scope => %{:* => :registry_read},
    Crane.Auditor.Reports => %{
      :list => :governance_read,
      :get => :governance_read,
      :stream => nil,
      :* => :governance
    },
    Crane.Auditor => %{
      :reports => :governance_read,
      :report => :governance_read,
      :kinds => nil,
      :* => :governance
    },
    Crane.Mandate.Registry => %{:* => nil},
    Crane.Mandate.PrivilegeRegistry => %{:* => nil},
    Crane.Mandate.Privilege => %{
      :held_by? => nil,
      :active? => nil,
      :applies_on? => nil,
      :wildcard? => nil
    },
    Crane.Mandate.Remedy => %{:* => :registry_read},
    Crane.Mandate.Gate => %{:* => nil},
    Crane.Mandate.Strength => %{:tool_action_strength => nil},
    Crane.Mandate.Actuator => %{:* => nil},
    Crane.Mandate.Standing => %{
      :check => :registry_read,
      :attested? => :registry_read,
      :admits? => :registry_read,
      :operator_admits? => :registry_read,
      :* => nil
    },
    Crane.Mandate.Origin => %{
      :of_job => :improvement_read,
      :operator_directive => :improvement_read,
      :operator_channel => :registry_read,
      :describe => nil,
      :* => nil
    },
    Crane.Mandate => %{:* => nil},
    Crane.Tool.PathResolution => %{
      :message => :filesystem_read,
      :hint => :filesystem_read,
      :entries => :filesystem_read,
      :deepest_existing => :filesystem_read,
      :match => nil,
      :nearest => nil,
      :ancestor => nil,
      :max_inline_entries => nil,
      :* => :filesystem_write
    },
    Crane.Delegation.Authority => %{:* => nil},
    Crane.Permissions => %{:* => nil},
    Crane.Permissions.ChannelPolicy => %{:* => nil},
    Crane.AddressBoard => %{
      :create => :board_write,
      :address => :board_write,
      :claim => :governance,
      :pick_up => :governance,
      :drop_pickup => :governance,
      :decline => :governance,
      :release => :governance,
      :update_status => :governance,
      :update_next_step => :governance,
      :archive => :governance,
      :record_decision => :board_decide,
      :get => :board_read,
      :all => :board_read,
      :all_pending => :board_read,
      :for_addressee => :board_read,
      :* => nil
    },
    Crane.Initiatives => %{
      :get => nil,
      :list => nil,
      :list_by_status => nil,
      :* => :board_write
    },
    Crane.Initiative => %{:* => nil},
    Crane.Improvement.CuriosityLoop => %{
      :fetch_topics => :improvement_read,
      :list_topics => :improvement_read,
      :mode => :improvement_read,
      :last_dispatch_at => :improvement_read,
      :reconstruct_topics => :improvement_read,
      :select_topic => :improvement_read,
      :classify_outcome => nil,
      :result_text => nil,
      :parse_verdicts => nil,
      :build_job_payload => nil,
      :topic_source_eligible? => nil,
      :topic_in_flight? => nil,
      :record_topic? => nil,
      :curiosity_topic => nil,
      :evidence_method => nil,
      :recover_last_dispatch => :improvement_read,
      :fetch_ineligible_actor_sources => :registry_read,
      :* => :improvement_topic
    },
    Crane.Improvement.GapDetector => %{:* => :eventlog_append},
    Crane.Orchestrator.Engine => %{
      :get_plan => nil,
      :list_active => nil,
      :responsible_actor => nil,
      :progress => nil,
      :* => :plan_mutation
    },
    Crane.Orchestrator.Ledger => %{:* => nil},
    Crane.Channels.StandingMedia => %{:* => :media_out},
    Crane.EventLog => %{:append => :eventlog_append, :fetch => :job_record_read, :* => nil},
    Crane.Deliveries => %{:record => :eventlog_append, :* => nil},
    Crane.EventStats => %{
      :build => nil,
      :valid_field? => nil,
      :operations => nil,
      :max_groups => nil,
      :* => :job_record_read
    },
    Crane.Channels.ConversationHistory => %{
      :turns => :job_record_read,
      :recent => :job_record_read,
      :list => :job_record_read,
      :conversations => :job_record_read,
      :* => nil
    },
    Crane.Literal => %{:* => nil},
    Crane.Audit => %{:* => :eventlog_append},
    Crane.ContextBuffer => %{:* => nil},
    Crane.Context.Provenance => %{
      :durable_scope => :job_record_read,
      :probe? => :job_record_read,
      :asked_event => :job_record_read,
      :durable_channel => :job_record_read,
      :asked_event_guarded => :job_record_read,
      :* => nil
    },
    Crane.ContextIndex => %{:* => nil},
    Crane.ContextHistory => %{:* => nil},
    Crane.CostLedger => %{
      :set_mode => :breaker_control,
      :configure => :breaker_control,
      :reset => :breaker_control,
      :record_grant => :spend_amplifier,
      :* => nil
    },
    Crane.StepBudget => %{:* => nil},
    Crane.Sandbox => %{:* => nil},
    Crane.Config.Overlay => %{:* => nil},
    Crane.TrajectoryExtractor => %{:* => :eventlog_append},
    Crane.ActorNotebook => %{
      :add => :actor_notebook,
      :resolve => :actor_notebook,
      :note_job_outcome => :actor_notebook,
      :compact => :actor_notebook,
      :entries => :actor_notebook_read,
      :open => :actor_notebook_read,
      :stats => :actor_notebook_read,
      :block => :actor_notebook_read,
      :chunk_texts => :actor_notebook_read,
      :* => nil
    },
    Crane.ActorBulletin => %{
      :post => :actor_bulletin,
      :ack => :actor_bulletin,
      :compact => :actor_bulletin,
      :entries => :actor_bulletin_read,
      :open => :actor_bulletin_read,
      :between => :actor_bulletin_read,
      :stats => :actor_bulletin_read,
      :block => :actor_bulletin_read,
      :correspondents => :actor_bulletin_read,
      :* => nil
    },
    Crane.Planes => %{
      :get => nil,
      :list => nil,
      :list_by_status => nil,
      :member_ids => nil,
      :member_ids_of => nil,
      :planes_for_initiative => nil,
      :mode_map => nil,
      :provenance_stamp => nil,
      :eligibility_consumer => nil,
      :observe_gap_id => nil,
      :* => :governance
    },
    Crane.Plane => %{:* => nil},
    Crane.PlaneResolver => %{:* => nil},
    Crane.ActorRole => %{:write => :actor_role_doc, :remove => :actor_role_doc, :* => nil},
    Crane.ActorContext => %{:* => nil},
    Crane.Channels.Intake => %{:* => nil},
    Crane.Connections => %{:* => nil},
    Crane.SenderAllowlist => %{:* => nil},
    Crane.Eligibility => %{:* => nil},
    Crane.PersistencePaths => %{
      :audit => :filesystem_write,
      :summary => :filesystem_write,
      :blocked => :filesystem_write,
      :at_risk => :filesystem_write,
      :log_audit => :filesystem_write,
      :probe_write => :filesystem_write,
      :* => nil
    },
    Crane.PhaseState => %{:* => nil},
    Crane.PhaseLive => %{:* => nil},
    Crane.Reflexion => %{:* => nil},
    Crane.Bootstrap => %{:kickstart => :board_write, :* => nil},
    Crane.Channels.MediaCallbacks => %{:* => nil},
    Crane.Vendor.HealthGate => %{
      :degrade => :breaker_control,
      :configure => :breaker_control,
      :reset => :breaker_control,
      :* => nil
    },
    Crane.Vendor.Failure => %{:* => nil},
    Crane.FailSoft => %{:* => nil},
    Crane.Vendor.BillingAlert => %{:observe => :eventlog_append, :* => nil},
    Crane.Vendor.ProfileHealth => %{
      :observe => :eventlog_append,
      :configure => :breaker_control,
      :reset => :breaker_control,
      :* => nil
    }
  }
  @inert_prefixes [
    Enum,
    Map,
    MapSet,
    List,
    String,
    Integer,
    Float,
    Kernel,
    Logger,
    Jason,
    DateTime,
    NaiveDateTime,
    Date,
    Time,
    Base,
    Regex,
    Keyword,
    Tuple,
    Access,
    Atom,
    Function,
    Process,
    Task,
    GenServer,
    Agent,
    Application,
    Exception,
    Stream,
    URI,
    Bitwise,
    Range,
    IO,
    Inspect,
    Module,
    Macro,
    Version,
    :binary,
    :lists,
    :maps,
    :crypto,
    :calendar,
    :timer,
    :unicode,
    :string,
    :math,
    :rand,
    :erlang,
    :ets,
    :persistent_term,
    :logger,
    :io_lib,
    :filename,
    :zlib,
    Decimal,
    Crane.Tool,
    Crane.Tool.Manifest,
    Crane.Tool.Lock,
    Crane.Permissions.Reach
  ]

  def primitives, do: @primitives

  @spec observe(module(), keyword()) :: {:ok, observation()} | {:error, term()}
  def observe(module, opts \\ []) when is_atom(module) do
    with {:ok, all_defs} <- definitions(module) do
      defs =
        case Keyword.get(opts, :only) do
          nil -> all_defs
          only -> Enum.filter(all_defs, fn {name_arity, _k, _m, _c} -> name_arity in only end)
        end

      calls =
        defs
        |> Enum.flat_map(fn {_name_arity, _kind, _meta, clauses} ->
          Enum.flat_map(clauses, fn {_meta, args, guards, body} ->
            remote_calls([args, guards, body])
          end)
        end)
        |> Enum.uniq()

      tool_refs =
        defs
        |> Enum.flat_map(fn {_na, _k, _m, clauses} ->
          Enum.flat_map(clauses, fn {_meta, args, guards, body} ->
            tool_module_refs([args, guards, body])
          end)
        end)
        |> Enum.uniq()
        |> Enum.reject(&(&1 == module))

      inherited =
        Enum.map(tool_refs, fn m ->
          case Manifest.of(m) do
            %Manifest{} = man -> {m, Manifest.total_reach(man)}
            nil -> {m, [:unclassified_callee]}
          end
        end)

      {mapped, unmapped} =
        Enum.reduce(calls, {[], []}, fn {mod, fun} = call, {m, u} ->
          case classify(mod, fun) do
            {:ok, nil} -> {m, u}
            {:ok, class} -> {[class | m], u}
            :unknown -> {m, [call | u]}
          end
        end)

      reach =
        (mapped ++ Enum.flat_map(inherited, fn {_m, r} -> r end))
        |> Enum.uniq()
        |> Enum.sort()

      {:ok,
       %{
         reach: reach,
         calls: Enum.sort(calls),
         inherited: inherited,
         unmapped: Enum.sort(unmapped)
       }}
    end
  end

  @spec audit(module()) :: {:ok, map()} | {:error, term()}
  def audit(module) when is_atom(module) do
    with {:ok, obs} <- observe(module) do
      manifest = Manifest.of(module)
      declared = if manifest, do: Manifest.total_reach(manifest), else: []

      {:ok,
       %{
         module: module,
         manifest: manifest,
         declared: declared,
         observed: obs.reach,
         undeclared: obs.reach -- declared,
         unmapped: obs.unmapped,
         inherited: obs.inherited
       }}
    end
  end

  @spec clean?(module()) :: boolean()
  def clean?(module) do
    case audit(module) do
      {:ok, %{manifest: %Manifest{}, undeclared: [], unmapped: []}} -> true
      _ -> false
    end
  end

  @spec classify(module(), atom()) :: {:ok, atom() | nil} | :unknown
  def classify(mod, fun) do
    cond do
      Map.has_key?(@primitives, mod) ->
        table = Map.fetch!(@primitives, mod)

        cond do
          Map.has_key?(table, fun) -> {:ok, Map.fetch!(table, fun)}
          Map.has_key?(table, :*) -> {:ok, Map.fetch!(table, :*)}
          true -> :unknown
        end

      tool_module?(mod) ->
        {:ok, nil}

      inert_module?(mod) ->
        {:ok, nil}

      crane_module?(mod) ->
        :unknown

      true ->
        :unknown
    end
  end

  @doc false
  def definitions(module) do
    with path when is_list(path) <- :code.which(module),
         {:ok, {^module, [debug_info: {:debug_info_v1, backend, data}]}} <-
           :beam_lib.chunks(path, [:debug_info]),
         {:ok, %{definitions: defs}} <- backend.debug_info(:elixir_v1, module, data, []) do
      {:ok, defs}
    else
      :non_existing -> {:error, :module_not_found}
      {:ok, {_, [debug_info: :none]}} -> {:error, :no_debug_info}
      {:error, :beam_lib, reason} -> {:error, {:beam_lib, reason}}
      other -> {:error, {:no_debug_info, other}}
    end
  end

  defp remote_calls(ast) do
    {_, acc} =
      Macro.prewalk(ast, [], fn
        {{:., _, [mod, fun]}, _, args} = node, acc
        when is_atom(mod) and is_atom(fun) and is_list(args) ->
          {node, [{mod, fun} | acc]}

        {:&, _, [{:/, _, [{{:., _, [mod, fun]}, _, []}, _arity]}]} = node, acc
        when is_atom(mod) and is_atom(fun) ->
          {node, [{mod, fun} | acc]}

        {:apply, _, [mod, fun, _args]} = node, acc when is_atom(mod) and is_atom(fun) ->
          {node, [{mod, fun} | acc]}

        {{:., _, [:erlang, :apply]}, _, [mod, fun, _]} = node, acc
        when is_atom(mod) and is_atom(fun) ->
          {node, [{mod, fun} | acc]}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp tool_module_refs(ast) do
    {_, acc} =
      Macro.prewalk(ast, [], fn
        mod, acc when is_atom(mod) ->
          if tool_module?(mod), do: {mod, [mod | acc]}, else: {mod, acc}

        node, acc ->
          {node, acc}
      end)

    acc
  end

  defp tool_module?(mod) when is_atom(mod) do
    case Atom.to_string(mod) do
      "Elixir.Crane.Tools." <> rest -> rest != "" and not String.contains?(rest, ".")
      _ -> false
    end
  end

  defp crane_module?(mod) when is_atom(mod),
    do: String.starts_with?(Atom.to_string(mod), "Elixir.Crane.")

  defp inert_module?(mod) when is_atom(mod) do
    mod in @inert_prefixes or
      case Atom.to_string(mod) do
        "Elixir." <> _ = s -> not String.starts_with?(s, "Elixir.Crane.") and not third_party?(s)
        _ -> false
      end
  end

  defp third_party?(s) do
    Enum.any?(
      [
        "Elixir.Req",
        "Elixir.Finch",
        "Elixir.Tesla",
        "Elixir.HTTPoison",
        "Elixir.Mint",
        "Elixir.Postgrex"
      ],
      &String.starts_with?(s, &1)
    )
  end
end
