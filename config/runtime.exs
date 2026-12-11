# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

import Config

if port = System.get_env("PORT") do
  config :crane, http_port: String.to_integer(port)
end

db_url = System.get_env("DATABASE_URL", "")

config :crane, Crane.Repo,
  url: db_url,
  pool_size: String.to_integer(System.get_env("POOL_SIZE", "5"))

config :crane, Crane.EventStore,
  url: db_url,
  pool_size: String.to_integer(System.get_env("EVENTSTORE_POOL_SIZE", "3"))

data_root = System.get_env("CRANE_DATA_ROOT", "/data")
data_path = &Path.join(data_root, &1)

for {key, env, default} <- [
      {:blackboard_path, "BLACKBOARD_PATH", "blackboard.json"},
      {:initiatives_path, "INITIATIVES_PATH", "initiatives.json"},
      {:planes_path, "PLANES_PATH", "planes.json"},
      {:pipeline_path, "PIPELINE_PATH", "governance/pipelines.json"},
      {:context_history_path, "CONTEXT_HISTORY_PATH", "context-history"},
      {:audit_path, "AUDIT_PATH", "audit"},
      {:eventlog_fallback_path, "EVENTLOG_FALLBACK_PATH", "eventlog_fallback.ndjson"},
      {:connector_error_log_dir, "CONNECTOR_ERROR_LOG_DIR", "connector-errors"},
      {:context_capsule_dir, "CONTEXT_CAPSULE_DIR", "capsules"},
      {:channel_inbox_path, "CHANNEL_INBOX_PATH", "channel-inbox"},
      {:fix_memory_decision_path, "FIX_MEMORY_DECISION_PATH", "governance/fix-memory-mode.json"},
      {:phase_shadow_log, "PHASE_SHADOW_LOG", "phase-shadow.ndjson"},
      {:auditor_path, nil, "auditor"},
      {:writable_actors_path, nil, "actors"},
      {:self_fingerprint_path, nil, "reflexion/self_fingerprint.json"},
      {:reflexion_path, nil, "reflexion/principles.jsonl"},
      {:reflexion_tags_path, nil, "reflexion/principle-tags.jsonl"},
      {:training_data_path, nil, "reflexion/training-decoupled.jsonl"},
      {:abstract_state_path, nil, "reflexion/abstract-states.jsonl"},
      {:code_proposals_root, nil, "governance/code-proposals"},
      {:scripts_root, nil, "governance/scripts"},
      {:evolution_reports_dir, nil, "governance/evolution/reports"},
      {:experiment_runtime_dir, nil, "governance/experiments"}
    ] do
  case env && System.get_env(env) do
    path when is_binary(path) and path != "" -> config :crane, [{key, path}]
    _ -> if config_env() != :test, do: config(:crane, [{key, data_path.(default)}])
  end
end

if config_env() == :test do
  config :crane,
    global_soul_path: Path.join(System.tmp_dir!(), "crane-test-global-soul-#{System.pid()}"),
    global_soul_board_items: false,
    self_knowledge_drift_mode: :off,
    notebook_staleness_mode: :off,
    credibility_replay_mode: :off,
    self_knowledge_record_build: false,
    self_fingerprint_path:
      Path.join(System.tmp_dir!(), "crane-test-self-fingerprint-#{System.pid()}.json")
else
  config :crane,
    global_soul_path: System.get_env("GLOBAL_SOUL_PATH", data_path.("governance/global-soul"))
end

if config_env() == :test do
  if root = System.get_env("CRANE_TEST_DATA_ROOT") do
    at = &Path.join(root, &1)

    config :crane,
      http_server: false,
      writable_actors_path: at.("actors"),
      blackboard_path: at.("blackboard.json"),
      initiatives_path: at.("initiatives.json"),
      planes_path: at.("planes.json"),
      pipeline_path: at.("governance/pipelines.json"),
      code_proposals_root: at.("governance/code-proposals"),
      scripts_root: at.("governance/scripts"),
      fix_memory_decision_path: at.("governance/fix-memory-mode.json"),
      eventlog_fallback_path: at.("eventlog_fallback.ndjson"),
      connector_error_log_dir: at.("connector-errors"),
      context_history_path: at.("context-history"),
      phase_shadow_log: at.("phase-shadow.ndjson"),
      auditor_path: at.("auditor"),
      context_capsule_dir: at.("capsules"),
      reflexion_path: at.("reflexion/principles.jsonl"),
      training_data_path: at.("reflexion/training-decoupled.jsonl"),
      abstract_state_path: at.("reflexion/abstract-states.jsonl"),
      write_workspace: [at.("artifact-features"), System.tmp_dir!()]
  end
end

if config_env() != :test do
  default_self_improvement =
    ~w(bootstrap critic doubt analyst researcher security-reviewer grilling)

  roster =
    case System.get_env("CRANE_SELF_IMPROVEMENT_PLANE") do
      nil -> default_self_improvement
      "" -> []
      csv -> csv |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    end

  config :crane, plane_seed_bindings: %{"self-improvement" => roster}
end

cond do
  path = System.get_env("CONVERSATION_HISTORY_PATH") ->
    config :crane, conversation_history_path: path

  path = System.get_env("CONTEXT_HISTORY_PATH") ->
    config :crane, conversation_history_path: Path.join(path, "conversations")

  config_env() != :test ->
    config :crane, conversation_history_path: data_path.("context-history/conversations")

  true ->
    :ok
end

config :crane,
       :conversation_memory,
       System.get_env("CRANE_CONVERSATION_MEMORY", "true") != "false" and config_env() != :test

if raw = System.get_env("CRANE_CONVERSATION_MEMORY_CHANNELS") do
  config :crane,
         :conversation_memory_channels,
         raw |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
end

if config_env() != :test do
  config :crane, actor_notebook_path: System.get_env("ACTOR_NOTEBOOK_PATH", data_path.("actors"))
else
  config :crane, actor_notebook_path: Path.join(System.tmp_dir!(), "crane-test-notebooks")
end

config :crane, :actor_notebook, System.get_env("CRANE_ACTOR_NOTEBOOK", "true") != "false"

if config_env() != :test do
  config :crane, priors_path: System.get_env("PRIORS_PATH", data_path.("reflexion/priors.jsonl"))
else
  config :crane, priors_path: Path.join(System.tmp_dir!(), "crane-test-priors/priors.jsonl")
end

config :crane, :priors, System.get_env("PRIORS", "on") != "off"

if config_env() != :test do
  config :crane,
    priors_evidence_path:
      System.get_env("PRIORS_EVIDENCE_PATH", data_path.("reflexion/priors-evidence.jsonl"))
else
  config :crane,
    priors_evidence_path: Path.join(System.tmp_dir!(), "crane-test-priors/priors-evidence.jsonl")
end

if config_env() != :test do
  config :crane, actor_bulletin_path: System.get_env("ACTOR_BULLETIN_PATH", data_path.("actors"))
else
  config :crane, actor_bulletin_path: Path.join(System.tmp_dir!(), "crane-test-bulletins")
end

config :crane, :actor_bulletin, System.get_env("CRANE_ACTOR_BULLETIN", "true") != "false"

config :crane,
       :conversation_semantic_recall,
       System.get_env("CRANE_CONVERSATION_SEMANTIC_RECALL") == "true"

config :bumblebee,
  cache_dir: System.get_env("BUMBLEBEE_CACHE_DIR", "/app/bumblebee-cache")

config :crane, actors_path: System.get_env("ACTORS_PATH", "/app/lib/crane-0.1.0/priv/actors")

if config_env() == :test do
  config :crane,
    auditor_scheduler: false,
    auditor_auto_review: false,
    auditor_test_warrants: true,
    auditor_board_items: false,
    auditor_path: Path.join(System.tmp_dir!(), "crane-test-auditor"),
    orchestrator_completion_push: false
end

case System.get_env("CRANE_STANDING_MEDIA_MODE") do
  "off" -> config :crane, standing_media_mode: :off
  "on" -> config :crane, standing_media_mode: :on
  _ -> :ok
end

if chat_id = System.get_env("CRANE_STANDING_MEDIA_CHAT_ID") do
  config :crane, standing_media_chat_id: chat_id
end

if cap = System.get_env("CRANE_STANDING_MEDIA_HOURLY_CAP") do
  case Integer.parse(cap) do
    {n, ""} when n >= 0 -> config :crane, standing_media_hourly_cap: n
    _ -> :ok
  end
end

if System.get_env("CRANE_TELEGRAM_BROKER_MANAGED") in ["1", "true"] do
  config :ex_gram,
    adapter: Crane.Channels.Telegram.BrokerAdapter,
    token: "broker-managed"
else
  if token = System.get_env("TELEGRAM_BOT_TOKEN") do
    config :ex_gram, token: token
  end
end

if url = System.get_env("VENDOR_MODEL_API_URL") do
  config :crane, :vendor_model_api_url, url
end

if key = System.get_env("VENDOR_MODEL_API_KEY") do
  config :crane, :vendor_model_api_key, key
end

if name = System.get_env("VENDOR_MODEL_NAME") do
  config :crane, :vendor_model_name, name

  price_in = System.get_env("VENDOR_MODEL_PRICE_INPUT_PER_MTOK")
  price_out = System.get_env("VENDOR_MODEL_PRICE_OUTPUT_PER_MTOK")

  if price_in && price_out do
    currency =
      case System.get_env("VENDOR_MODEL_PRICE_CURRENCY", "USD") do
        "USD" ->
          :USD

        "EUR" ->
          :EUR

        other ->
          raise ArgumentError, "VENDOR_MODEL_PRICE_CURRENCY must be USD or EUR, got: #{inspect(other)}"
      end

    for {var, value} <- [
          {"VENDOR_MODEL_PRICE_INPUT_PER_MTOK", price_in},
          {"VENDOR_MODEL_PRICE_OUTPUT_PER_MTOK", price_out}
        ],
        not Regex.match?(~r/^\d{1,12}(\.\d{1,12})?$/, value) do
      raise ArgumentError, "#{var} must be a non-negative decimal, got: #{inspect(value)}"
    end

    config :crane, Crane.Vendor.PriceBook,
      overrides: %{
        {:default, name} => %{
          unit: :per_mtok,
          input: {price_in, currency},
          output: {price_out, currency}
        }
      }
  end
end

if socket = System.get_env("CRANE_SECRETS_BROKER_SOCKET") do
  config :crane, :secrets_broker_socket, socket
end

if System.get_env("CRANE_DELIVERY_INSTRUCTIONS") in ["off", "false", "0"] do
  config :crane, delivery_instructions: false
end

if System.get_env("CRANE_TELEGRAM_BROKER_MANAGED") in ["1", "true"] do
  config :crane, :telegram_broker_managed, true
end

default_local_llm_host =
  if config_env() == :test, do: "127.0.0.1", else: "host.containers.internal"

config :crane, Crane.LocalBackends,
  llamacpp: %{
    host: System.get_env("LOCAL_LLM_HOST", default_local_llm_host),
    port: String.to_integer(System.get_env("LOCAL_LLM_PORT", "8080")),
    wire_shape: :openai
  }

if config_env() != :test do
  config :crane, :routing_preference, :prefer_remote
end

case System.get_env("CRANE_ROUTING_MODE") do
  nil ->
    if config_env() != :test, do: config(:crane, :routing_mode, :remote_only)

  mode when mode in ["local_only", "hybrid", "remote_only", "both"] ->
    config :crane, :routing_mode, String.to_atom(mode)

  other ->
    raise ArgumentError,
          "CRANE_ROUTING_MODE must be one of local_only|remote_only|both (or legacy hybrid), got: #{inspect(other)}"
end

case System.get_env("CRANE_TOOL_COMPLETION_ROUTE") do
  nil ->
    :ok

  "routed" ->
    config :crane, :tool_completion_route, :routed

  "local" ->
    config :crane, :tool_completion_route, :local

  other ->
    raise ArgumentError,
          "CRANE_TOOL_COMPLETION_ROUTE must be one of routed|local, got: #{inspect(other)}"
end

case System.get_env("CRANE_ROUTING_PREFERENCE") do
  nil ->
    :ok

  "remote" ->
    config :crane, :routing_preference, :prefer_remote

  "local" ->
    config :crane, :routing_preference, :prefer_local

  "neutral" ->
    config :crane, :routing_preference, :neutral

  other ->
    raise ArgumentError,
          "CRANE_ROUTING_PREFERENCE must be one of local|remote|neutral, got: #{inspect(other)}"
end

if prof = System.get_env("CRANE_ROUTING_REMOTE_PROFILE") do
  config :crane, :routing_remote_profile, String.to_atom(prof)
end

config :crane, :routing_probe_local, config_env() != :test

if config_env() != :test do
  config :crane, :llm_budget_enforce, System.get_env("LLM_BUDGET_ENFORCE") in ["1", "true"]
end

llm_budget_autoarm? = System.get_env("LLM_BUDGET_AUTOARM") in ["1", "true"]
vendor_budget_autoarm? = System.get_env("VENDOR_BUDGET_AUTOARM") in ["1", "true"]

if llm_budget_autoarm? do
  config :crane, :llm_budget_autoarm,
    max_calls: String.to_integer(System.get_env("LLM_BUDGET_AUTOARM_MAX_CALLS", "5000")),
    window_minutes: String.to_integer(System.get_env("LLM_BUDGET_AUTOARM_WINDOW_MINUTES", "120"))
end

if vendor_budget_autoarm? do
  config :crane, :vendor_budget_autoarm,
    max_calls: String.to_integer(System.get_env("VENDOR_BUDGET_AUTOARM_MAX_CALLS", "1500")),
    window_minutes:
      String.to_integer(System.get_env("VENDOR_BUDGET_AUTOARM_WINDOW_MINUTES", "120"))
end

if config_env() != :test do
  cost_ledger_mode =
    case System.get_env("CRANE_COST_LEDGER_MODE", "enforce") do
      "observe" ->
        :observe

      "alert" ->
        :alert

      "enforce" ->
        :enforce

      other ->
        raise ArgumentError,
              "CRANE_COST_LEDGER_MODE must be observe|alert|enforce, got: #{inspect(other)}"
    end

  config :crane, :cost_ledger, mode: cost_ledger_mode
end

if config_env() != :test do
  graph_patch_mode =
    case System.get_env("CRANE_GRAPH_PATCH_MODE", "enforce") do
      "observe" ->
        :observe

      "enforce" ->
        :enforce

      other ->
        raise ArgumentError,
              "CRANE_GRAPH_PATCH_MODE must be observe|enforce, got: #{inspect(other)}"
    end

  config :crane, :graph_patch_mode, graph_patch_mode
end

if config_env() != :test do
  spawn_triage_mode =
    case System.get_env("CRANE_SPAWN_TRIAGE_MODE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_SPAWN_TRIAGE_MODE must be observe|enact|off, got: #{inspect(other)}"
    end

  config :crane, :spawn_triage_mode, spawn_triage_mode
end

if config_env() != :test do
  audit_followup_mode =
    case System.get_env("CRANE_AUDIT_FOLLOWUP_MODE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_AUDIT_FOLLOWUP_MODE must be observe|enact|off, got: #{inspect(other)}"
    end

  config :crane, :audit_followup_mode, audit_followup_mode
end

if config_env() != :test do
  investigation_route =
    case System.get_env("CRANE_INVESTIGATION_ROUTE", "on") do
      "on" ->
        :on

      "off" ->
        :off

      other ->
        raise ArgumentError, "CRANE_INVESTIGATION_ROUTE must be on|off, got: #{inspect(other)}"
    end

  config :crane, :investigation_route, investigation_route
end

if config_env() != :test do
  config :crane,
         :conversation_ledger,
         (case System.get_env("CRANE_CONVERSATION_LEDGER", "on") do
            "off" -> false
            _ -> true
          end)
end

if config_env() != :test do
  naming_route =
    case System.get_env("CRANE_SPAWN_TRIAGE_NAMING_ROUTE", "enact") do
      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_SPAWN_TRIAGE_NAMING_ROUTE must be enact|off, got: #{inspect(other)}"
    end

  config :crane, :spawn_triage_naming_route, naming_route
end

if config_env() != :test do
  gap_notice_mode =
    case System.get_env("CRANE_GAP_NOTICE_MODE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_GAP_NOTICE_MODE must be observe|enact|off, got: #{inspect(other)}"
    end

  config :crane, :gap_notice_mode, gap_notice_mode
end

if config_env() != :test do
  denial_recurrence_mode =
    case System.get_env("CRANE_DENIAL_RECURRENCE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_DENIAL_RECURRENCE must be observe|enact|off, got: #{inspect(other)}"
    end

  config :crane, :denial_recurrence_mode, denial_recurrence_mode
end

if config_env() != :test do
  routine_shapes_mode =
    case System.get_env("CRANE_ROUTINE_SHAPES_MODE", "observe") do
      "observe" ->
        :observe

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_ROUTINE_SHAPES_MODE must be observe|off, got: #{inspect(other)}"
    end

  config :crane, :routine_shapes_mode, routine_shapes_mode
end

if config_env() != :test do
  routine_profile_mode =
    case System.get_env("CRANE_ROUTINE_PROFILE_MODE", "observe") do
      "observe" ->
        :observe

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_ROUTINE_PROFILE_MODE must be observe|off, got: #{inspect(other)}"
    end

  config :crane, :routine_profile_mode, routine_profile_mode

  config :crane,
         :routine_prefetch_keys,
         System.get_env("CRANE_ROUTINE_PREFETCH_KEYS", "")
         |> String.split(",", trim: true)
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == ""))
end

if config_env() != :test do
  request_history_mode =
    case System.get_env("CRANE_REQUEST_HISTORY_MODE", "off") do
      "observe" ->
        :observe

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_REQUEST_HISTORY_MODE must be observe|off, got: #{inspect(other)}"
    end

  config :crane, :request_history_mode, request_history_mode

  config :crane,
         :request_history_keys,
         System.get_env("CRANE_REQUEST_HISTORY_KEYS", "")
         |> String.split(",", trim: true)
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == ""))
end

if config_env() != :test do
  routine_tier_audit_mode =
    case System.get_env("CRANE_ROUTINE_TIER_AUDIT_MODE", "observe") do
      "observe" ->
        :observe

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_ROUTINE_TIER_AUDIT_MODE must be observe|off, got: #{inspect(other)}"
    end

  config :crane, :routine_tier_audit_mode, routine_tier_audit_mode

  config :crane,
         :routine_tier_keys,
         System.get_env("CRANE_ROUTINE_TIER_KEYS", "")
         |> String.split(",", trim: true)
         |> Enum.map(&String.trim/1)
         |> Enum.reject(&(&1 == ""))
end

if config_env() != :test do
  trace_mode =
    case System.get_env("CRANE_TRACE_MODE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError, "CRANE_TRACE_MODE must be observe|enact|off, got: #{inspect(other)}"
    end

  config :crane, :trace_mode, trace_mode

  channels = fn env, default ->
    System.get_env(env, default)
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  engineer_channel = if System.get_env("CRANE_ENGINEER_ENABLED") in ["1", "true"], do: "engineer"

  config :crane,
         :trace_enact_channels,
         channels.("CRANE_TRACE_ENACT_CHANNELS", engineer_channel || "")

  config :crane,
         :trace_closer_view_channels,
         channels.(
           "CRANE_TRACE_CLOSER_VIEW_CHANNELS",
           Enum.join(Enum.reject([engineer_channel, "operator", "telegram_operator"], &is_nil/1), ",")
         )

  trace_triage_animation =
    case System.get_env("CRANE_TRACE_TRIAGE_ANIMATION", "observe") do
      "enact" ->
        :enact

      "observe" ->
        :observe

      other ->
        raise ArgumentError,
              "CRANE_TRACE_TRIAGE_ANIMATION must be enact|observe, got: #{inspect(other)}"
    end

  config :crane, :trace_triage_animation, trace_triage_animation

  evolution_mode =
    case System.get_env("CRANE_EVOLUTION_MODE", "observe") do
      "enact" ->
        :enact

      "observe" ->
        :observe

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_EVOLUTION_MODE must be enact|observe|off, got: #{inspect(other)}"
    end

  config :crane, :evolution_mode, evolution_mode
  config :crane, :evolution_mode_boot, evolution_mode

  evolution_doors_observe =
    System.get_env("CRANE_EVOLUTION_DOORS_OBSERVE", "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  case evolution_doors_observe -- ~w(script soul role form experiment code spawn close) do
    [] ->
      :ok

    unknown ->
      raise ArgumentError, "CRANE_EVOLUTION_DOORS_OBSERVE has unknown doors: #{inspect(unknown)}"
  end

  config :crane, :evolution_doors, Map.new(evolution_doors_observe, &{&1, :observe})

  config :crane,
         :orchestrator_watch_recruit,
         (case System.get_env("CRANE_ORCHESTRATOR_WATCH_RECRUIT", "trace") do
            "trace" ->
              :trace

            "observe" ->
              :observe

            other ->
              raise ArgumentError,
                    "CRANE_ORCHESTRATOR_WATCH_RECRUIT must be trace|observe, got: #{inspect(other)}"
          end)

  config :crane,
         :gap_notice_builders,
         System.get_env("CRANE_GAP_NOTICE_BUILDERS", "true") == "true"

  config :crane,
         :audit_followup_build_need,
         (case System.get_env("CRANE_AUDIT_FOLLOWUP_BUILD_NEED", "trace") do
            "trace" ->
              :trace

            "off" ->
              :off

            other ->
              raise ArgumentError,
                    "CRANE_AUDIT_FOLLOWUP_BUILD_NEED must be trace|off, got: #{inspect(other)}"
          end)

  evolution_report_notice =
    case System.get_env("CRANE_EVOLUTION_REPORT_NOTICE", "board") do
      "board_and_operator" ->
        :board_and_operator

      "board" ->
        :board

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_EVOLUTION_REPORT_NOTICE must be board_and_operator|board|off, got: #{inspect(other)}"
    end

  config :crane, :evolution_report_notice, evolution_report_notice

  curiosity_window_slots =
    case System.get_env("CRANE_CURIOSITY_WINDOW_SLOTS", "00:00,12:00") do
      "off" ->
        []

      spec ->
        spec
        |> String.split(",", trim: true)
        |> Enum.map(fn slot ->
          with [_, h, m] <- Regex.run(~r/^\s*(\d{1,2}):(\d{2})\s*$/, slot),
               {h, m} when h in 0..23 and m in 0..59 <-
                 {String.to_integer(h), String.to_integer(m)} do
            {h, m}
          else
            _ ->
              raise ArgumentError,
                    "CRANE_CURIOSITY_WINDOW_SLOTS must be HH:MM[,HH:MM…] or off, got: #{inspect(spec)}"
          end
        end)
    end

  config :crane, :curiosity_window_slots_utc, curiosity_window_slots

  activation_kinds =
    System.get_env("CRANE_TRACE_ACTIVATION_KINDS", "")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  if Code.ensure_loaded?(Crane.Trace) do
    case (activation_kinds -- ["all"]) -- Crane.Trace.kinds() do
      [] ->
        :ok

      unknown ->
        raise ArgumentError,
              "CRANE_TRACE_ACTIVATION_KINDS has unknown trace kinds: #{inspect(unknown)} (known: #{Enum.join(Crane.Trace.kinds(), ", ")})"
    end
  end

  if "gap:need" in activation_kinds,
    do:
      raise(
        ArgumentError,
        "CRANE_TRACE_ACTIVATION_KINDS must not include gap:need (S2's triage arm owns it; CRANE_TRACE_TRIAGE_ANIMATION)"
      )

  config :crane, :trace_activation_kinds, activation_kinds

  config :crane,
         :trace_enact_search_tiers,
         System.get_env("CRANE_TRACE_ENACT_SEARCH_TIERS", "false") in ["true", "1"]
end

if config_env() != :test do
  {curiosity_loop_mode, curiosity_event_trigger_mode} =
    case System.get_env("CRANE_CURIOSITY_MODE", "observe") do
      "active" ->
        {:active, :active}

      "observe" ->
        {:observe, :observe}

      "off" ->
        {:off, :off}

      other ->
        raise ArgumentError,
              "CRANE_CURIOSITY_MODE must be active|observe|off, got: #{inspect(other)}"
    end

  config :crane,
    curiosity_loop_mode: curiosity_loop_mode,
    curiosity_event_trigger_mode: curiosity_event_trigger_mode

  auditor_scheduler =
    case System.get_env("CRANE_AUDITOR_SCHEDULE", "on") do
      "on" ->
        true

      "off" ->
        false

      other ->
        raise ArgumentError, "CRANE_AUDITOR_SCHEDULE must be on|off, got: #{inspect(other)}"
    end

  config :crane, :auditor_scheduler, auditor_scheduler

  orchestrator_watch_mode =
    case System.get_env("CRANE_ORCHESTRATOR_WATCH_MODE", "off") do
      "off" ->
        :off

      "observe" ->
        :observe

      other ->
        raise ArgumentError,
              "CRANE_ORCHESTRATOR_WATCH_MODE must be off|observe, got: #{inspect(other)}"
    end

  config :crane, :orchestrator_watch_mode, orchestrator_watch_mode

  sandbox_require_fence =
    case System.get_env("CRANE_SANDBOX_REQUIRE_FENCE", "true") do
      "true" ->
        true

      "false" ->
        false

      other ->
        raise ArgumentError,
              "CRANE_SANDBOX_REQUIRE_FENCE must be true|false, got: #{inspect(other)}"
    end

  config :crane, :sandbox_require_fence, sandbox_require_fence

  memory_lessons =
    case System.get_env("CRANE_MEMORY_LESSONS", "on") do
      "on" ->
        true

      "off" ->
        false

      other ->
        raise ArgumentError, "CRANE_MEMORY_LESSONS must be on|off, got: #{inspect(other)}"
    end

  config :crane, :memory_lessons, memory_lessons
end

if config_env() != :test do
  wake_mode =
    case System.get_env("CRANE_WAKE_MODE", "enact") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError, "CRANE_WAKE_MODE must be observe|enact|off, got: #{inspect(other)}"
    end

  config :crane, :wake_mode, wake_mode
end

if config_env() != :test do
  asked_before_mode =
    case System.get_env("CRANE_ASKED_BEFORE_MODE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_ASKED_BEFORE_MODE must be observe|enact|off, got: #{inspect(other)}"
    end

  config :crane, :asked_before_mode, asked_before_mode

  reask_seconds =
    case Integer.parse(System.get_env("CRANE_WORK_COMPLETE_REASK_SECONDS", "0")) do
      {n, ""} when n >= 0 ->
        n

      _ ->
        raise ArgumentError,
              "CRANE_WORK_COMPLETE_REASK_SECONDS must be a whole number of seconds, 0 or more"
    end

  config :crane, :work_complete_reask_seconds, reask_seconds
end

if config_env() != :test do
  plane_mode =
    case System.get_env("CRANE_PLANE_MODE", "observe") do
      "observe" ->
        :observe

      "enforce" ->
        :enforce

      other ->
        raise ArgumentError,
              "CRANE_PLANE_MODE must be observe|enforce, got: #{inspect(other)}"
    end

  config :crane, :plane_mode, plane_mode
end

if config_env() != :test do
  history_view =
    case System.get_env("CRANE_HISTORY_VIEW", "ladder") do
      "drop" ->
        :drop

      "ladder" ->
        :ladder

      other ->
        raise ArgumentError,
              "CRANE_HISTORY_VIEW must be drop|ladder, got: #{inspect(other)}"
    end

  config :crane, :history_view, history_view
end

if config_env() != :test do
  discover_mode =
    case System.get_env("CRANE_DISCOVER_MODE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      "auto" ->
        :auto

      other ->
        raise ArgumentError,
              "CRANE_DISCOVER_MODE must be observe|enact|auto, got: #{inspect(other)}"
    end

  config :crane, :discover_mode, discover_mode
end

if config_env() != :test do
  decompose_mode =
    case System.get_env("CRANE_DECOMPOSE_MODE", "observe") do
      "observe" ->
        :observe

      "enact" ->
        :enact

      other ->
        raise ArgumentError,
              "CRANE_DECOMPOSE_MODE must be observe|enact, got: #{inspect(other)}"
    end

  config :crane, :decompose_mode, decompose_mode
end

if config_env() != :test and
     System.get_env("CRANE_ENGINEER_REACT_BYPASS") in ["1", "true"] do
  config :crane, :engineer_react_bypass, true
end

if System.get_env("CRANE_BYPASS_SEMANTIC_FALLBACK") in ["1", "true"] do
  config :crane, :bypass_semantic_fallback, true
end

if System.get_env("CRANE_ENGINEER_ENABLED") in ["1", "true"] do
  config :crane, :engineer_channel_enabled, true
end

if System.get_env("PHASE_SHADOW") in ["1", "true"] do
  config :crane, phase_shadow_enabled: true
end


if System.get_env("SOURCE_CHECK_WEB") in ["on", "true", "1"] do
  config :crane, source_check_web: true
end

if System.get_env("SOURCE_CHECK") in ["off", "false", "0"] do
  config :crane, source_check: false
end


if System.get_env("TEACHING_DRAW") in ["off", "false", "0"] do
  config :crane, teaching_draw: :off
end

case System.get_env("INLINE_ANNOTATION_MODE") do
  "shadow" -> config :crane, inline_annotation_mode: :shadow
  "enact" -> config :crane, inline_annotation_mode: :enact
  _ -> :ok
end

case System.get_env("FIX_MEMORY_MODE") do
  "off" -> config :crane, fix_memory_mode: :off
  "observe" -> config :crane, fix_memory_mode: :observe
  "enact" -> config :crane, fix_memory_mode: :enact
  _ -> :ok
end

case Integer.parse(System.get_env("REFLEXION_HOLDOUT_PERCENT") || "") do
  {pct, ""} when pct in 0..100 -> config :crane, reflexion_holdout_percent: pct
  _ -> :ok
end

if System.get_env("REFLEXION_SCOPE_FILTER") in ["off", "false", "0"] do
  config :crane, reflexion_scope_filter: false
end

if System.get_env("REFLEXION_RETRACTION_BAR") in ["off", "false", "0"] do
  config :crane, reflexion_retraction_bar: :off
end

if System.get_env("REPORT_READOUT_SUPPORT") in ["off", "false", "0"] do
  config :crane, report_readout_support: false
end

if System.get_env("REPORT_REFUTATION_CHECK") in ["off", "false", "0"] do
  config :crane, report_refutation_check: false
end

if System.get_env("REPORT_EFFECT_LEADING_CLAIM") in ["off", "false", "0"] do
  config :crane, report_effect_leading_claim: false
end

case System.get_env("REFUTATION_ARMED_TOOLS") do
  nil ->
    :ok

  "" ->
    config :crane, refutation_armed_tools: []

  list ->
    config :crane,
      refutation_armed_tools:
        list |> String.split(",") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
end

if System.get_env("NUMBER_PROVENANCE_MODE") in ["off", "false", "0"] do
  config :crane, number_provenance_mode: :off
end

if System.get_env("REPORT_READING_BINDING") in ["off", "false", "0"] do
  config :crane, report_reading_binding: false
end

if System.get_env("MODEL_TEXT_NOT_EVIDENCE") in ["off", "false", "0"] do
  config :crane, model_text_not_evidence: false
end

if System.get_env("READOUT_EVIDENCE") in ["off", "false", "0"] do
  config :crane, readout_evidence: false
end

if System.get_env("REFLEXION_QUOTED_REPORTS") in ["show", "legacy", "on"] do
  config :crane, reflexion_quoted_reports: :show
end

if System.get_env("LITERAL_SEGREGATION") in ["off", "false", "0"] do
  config :crane, literal_segregation: false
end

case System.get_env("CONTEXT_SEAMS") do
  s when is_binary(s) and s != "" -> config :crane, context_seams: s
  _ -> :ok
end

if System.get_env("PHASE_GRAMMAR") in ["1", "true"] do
  config :crane, phase_grammar_enabled: true
end

if config_env() != :test and System.get_env("PHASE_LIVE", "true") in ["1", "true"] do
  config :crane, phase_live_enabled: true
end

if System.get_env("CRANE_MCP_ENABLED") in ["1", "true"] do
  config :crane, mcp_server_enabled: true
end

if System.get_env("CRANE_CODEACT_ENABLED") in ["1", "true"] do
  config :crane, codeact_enabled: true
end

case System.get_env("CRANE_CODEACT_ACTORS") do
  nil ->
    :ok

  "" ->
    :ok

  "all" ->
    config :crane, codeact_allowed_actors: :all

  list ->
    config :crane,
      codeact_allowed_actors: String.split(list, ",", trim: true) |> Enum.map(&String.trim/1)
end

case System.get_env("CRANE_CODEACT_CAPS") do
  nil ->
    :ok

  "" ->
    :ok

  list ->
    config :crane,
      codeact_capabilities: String.split(list, ",", trim: true) |> Enum.map(&String.trim/1)
end

case System.get_env("CRANE_WRITE_WORKSPACE") do
  empty when empty in [nil, ""] ->
    if config_env() != :test,
      do: config(:crane, write_workspace: [data_path.("artifact-features"), "/tmp"])

  list ->
    config :crane,
      write_workspace: String.split(list, ":", trim: true) |> Enum.map(&String.trim/1)
end

case System.get_env("CRANE_CARVE_INS") do
  nil ->
    :ok

  "" ->
    :ok

  spec ->
    pairs =
      spec
      |> String.split(",", trim: true)
      |> Enum.map(fn pair ->
        case String.split(String.trim(pair), "=", parts: 2) do
          [name, state] when state in ["on", "off"] ->
            {String.to_atom(String.trim(name)), String.to_atom(state)}

          _ ->
            raise ArgumentError, "CRANE_CARVE_INS entry must be name=on|off, got #{inspect(pair)}"
        end
      end)

    config :crane, carve_in_switches: Map.new(pairs)
end

code_ladder_spec = System.get_env("CRANE_CODE_LADDER")

code_ladder =
  if Code.ensure_loaded?(Crane.Code.Ladder) do
    Crane.Code.Ladder.parse_config!(code_ladder_spec)
  else
    if code_ladder_spec not in [nil, ""],
      do:
        raise(
          ArgumentError,
          "CRANE_CODE_LADDER is set but Crane.Code.Ladder cannot be loaded to validate it"
        )

    %{r1: :mentored, r2: :mentored, r3: :mentored, r4: :mentored}
  end

config :crane, :code_ladder, code_ladder

if config_env() != :test do
  code_judge_mode =
    case System.get_env("CRANE_CODE_JUDGE_MODE", "off") do
      "enact" ->
        :enact

      "observe" ->
        :observe

      "off" ->
        :off

      other ->
        raise ArgumentError,
              "CRANE_CODE_JUDGE_MODE must be enact|observe|off, got: #{inspect(other)}"
    end

  config :crane, :code_judge_mode, code_judge_mode
end

if config_env() == :test do
  config :crane, cascade_guard_mode: :observe
end

if config_env() == :test do
  config :crane, governance_ledger_route: false
end

if config_env() == :test do
  config :crane, claim_reading_observe: false
end

config :crane,
       :vendor_structured_output_profiles,
       System.get_env("VENDOR_STRUCTURED_OUTPUT_PROFILES", "")
       |> String.split(",", trim: true)
       |> Enum.map(&String.to_atom(String.trim(&1)))
