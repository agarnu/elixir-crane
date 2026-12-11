# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.VendorModel do
  @moduledoc """
  Tool that sends a prompt to a vendor-hosted chat completion API under a configured provider
  profile and model. Its manifest declares vendor and network egress, and adds locks that turn
  calls to unapproved models or unconfigured profiles into onboarding decisions. Execution
  refuses the call unless remote routing is allowed, the profile is granted to the job, the
  profile is configured, and the vendor budget check passes, and only then performs a metered
  request. Model parameters may be placeholders naming a capability tier, which are resolved
  before the call.
  - manifest/0: declares reach and the onboarding locks for models outside the approved set
    and for unconfigured profiles.
  - execute/1: applies the routing, grant, configuration, and budget gates before a metered
    call.
  - normalize_params/1: resolves tier placeholders in the model parameter to concrete model
    identifiers.
  - chat_metered/4: metered chat entry point for internal callers.
  - served_provider/1, prompt_cache_telemetry/1, reasoning_tokens/1: read provider and usage
    details from results.
  """
  @behaviour Crane.Tool
  @impl true
  def manifest do
    approved = Crane.Vendor.ModelRegistry.approved_models()
    profiles = Crane.Vendor.Profiles.configured_ids() |> Enum.map(&to_string/1)

    Crane.Tool.Manifest.new(
      reach: [:vendor_egress, :network_egress, :eventlog_append],
      key: ["profile", "model"],
      locks: [
        [
          when: %{"model" => {:not, {:in, approved}}},
          reach: [:vendor_onboarding],
          key: ["profile", "model"],
          note:
            "a model outside the pre-approved set (not greenlit in Crane.Vendor.ModelRegistry) — onboarding it is a decision, not a routine call"
        ],
        [
          when: %{"profile" => {:not, {:in, profiles}}},
          reach: [:vendor_onboarding],
          key: ["profile", "model"],
          note:
            "a vendor profile that is not configured — onboarding a provider is a decision, not a routine call"
        ]
      ],
      note:
        "third-party API under a vendor credential, real dollar spend; routine use is governed by VendorBudget/CostLedger"
    )
  end

  require Logger
  alias Crane.{CostLedger, EventLog, VendorBudget}

  alias Crane.Vendor.{
    BillingAlert,
    CostGate,
    Failure,
    HealthGate,
    ModelRegistry,
    PriceBook,
    ProfileGrant,
    ProfileHealth,
    Profiles,
    SpendCap,
    StructuredOutput,
    Usage,
    Wire
  }

  @default_max_tokens 4096
  @default_temperature 0.5
  @default_timeout_ms 300_000

  @impl true
  def describe do
    %{
      name: "vendor_model",
      capabilities: ["vendor-llm", "external-api"],
      description:
        "Call a vendor LLM API (OpenAI-compatible /chat/completions) with a profile/model you " <>
          "choose. Requires the selected profile to be configured (base_url/api_key) and the dedicated " <>
          "VendorBudget circuit breaker to be armed; fails closed otherwise. Costs real money — use sparingly.",
      params: [
        %{
          name: "prompt",
          type: "string",
          required: true,
          description: "the prompt text",
          default: nil
        },
        %{
          name: "profile",
          type: "string",
          required: false,
          description:
            "provider id (default: \"default\", the provider of the workhorse role)",
          default: "default"
        },
        %{
          name: "model",
          type: "string",
          required: false,
          description:
            "call this exact vendor model; when omitted, a weighted draw over the vendor's " <>
              "greenlit workhorse models (Crane.Vendor.ModelRegistry) picks one. Instead of a model id you may " <>
              "write a PLACEHOLDER that names a tier by capability number + purpose letter (a = language, " <>
              "b = vision to text): [model_2a] = the routine workhorse primary, [model_3a] = the " <>
              "stronger (critical-node) primary, [model_4a] = the escalation primary (needs a grant), " <>
              "[model_3a.2] = the tier's second model, [model_3a_20300101] = whoever was 3a's primary around " <>
              "that date, and (temperature=0.2,max_tokens=800,reasoning_effort=high) in the brackets overrides " <>
              "those call parameters. Model ids rot when a model is retired; placeholders do not.",
          default: nil
        },
        %{
          name: "max_tokens",
          type: "integer",
          required: false,
          description: "max tokens to generate (default 4096)",
          default: @default_max_tokens
        },
        %{
          name: "temperature",
          type: "float",
          required: false,
          description: "sampling temperature (default 0.5)",
          default: @default_temperature
        }
      ]
    }
  end

  @impl true
  def normalize_params(%{"model" => model} = params) when is_binary(model) do
    if Crane.Vendor.ModelTiers.placeholder?(model) do
      vendor = placeholder_vendor(Map.get(params, "profile", "default"))

      case Crane.Vendor.ModelTiers.normalize_model_param(params, vendor,
             withdrawn: withdrawn_models(vendor)
           ) do
        {:ok, normalized} ->
          {:ok, normalized}

        {:error, reason} ->
          {:error, :schema,
           "vendor_model: model placeholder #{inspect(model)} does not resolve: #{inspect(reason)}"}
      end
    else
      {:ok, params}
    end
  end

  def normalize_params(params), do: {:ok, params}

  defp placeholder_vendor("default"), do: remote_profile()
  defp placeholder_vendor(:default), do: remote_profile()

  defp placeholder_vendor(id) when is_binary(id) do
    try do
      String.to_existing_atom(id)
    rescue
      ArgumentError -> remote_profile()
    end
  end

  defp placeholder_vendor(id) when is_atom(id), do: id

  defp remote_profile, do: Application.get_env(:crane, :routing_remote_profile, :default)

  @impl true
  def execute(%{"__job_id__" => job_id, "prompt" => prompt} = params)
      when is_binary(prompt) do
    if String.trim(prompt) == "" do
      {:error, :schema, "prompt cannot be empty"}
    else
      with {:ok, params} <- normalize_params(params),
           :ok <- Crane.Routing.ensure_remote_allowed(),
           {:ok, profile} <- resolve_profile(params),
           :ok <- ProfileGrant.require(job_id, profile, params),
           :ok <- ensure_configured(profile),
           :ok <- VendorBudget.check() do
        run_metered(job_id, profile, [%{role: "user", content: prompt}], params)
      else
        error -> gate_error(error)
      end
    end
  end

  defp gate_error({:error, :schema, _msg} = refused), do: refused

  defp gate_error({:error, :remote_routing_disallowed}) do
    {:error, :execution,
     "vendor_model refused: routing mode is local_only (CRANE_ROUTING_MODE) — remote/vendor calls are categorically disabled"}
  end

  defp gate_error({:error, {:unknown_profile, id}}) do
    {:error, :execution,
     "vendor_model: unknown profile #{inspect(id)} — configure it under `config :crane, Crane.Vendor.Profiles`"}
  end

  defp gate_error({:error, {:profile_grant_required, id}}) do
    {:error, :execution,
     "vendor_model: profile #{inspect(id)} is closed to this job — it opens only under a " <>
       "vendor_profile:route key (one actor, a segment, or global; Crane.Vendor.ProfileGrant). " <>
       "Naming the profile is not enough; ask the operator, do not retry"}
  end

  defp gate_error({:error, :not_configured}), do: {:error, :execution, no_provider_message()}

  defp gate_error({:error, :shed}) do
    {:error, :execution,
     "shed by VendorBudget: this call's class is past its share of the vendor window or in a runaway " <>
       "(Crane.VendorBudget.status/0 says which) — the planner is still served; use the fallback"}
  end

  defp gate_error({:error, budget_reason}) do
    {:error, :execution,
     "blocked by VendorBudget circuit breaker (#{inspect(budget_reason)}) — arm via Crane.VendorBudget.arm/2"}
  end

  @doc "The error text for a model call made while no provider is configured."
  @spec no_provider_message() :: String.t()
  def no_provider_message do
    "no provider configured: refusing the model call. Configure providers with the installer " <>
      "(CRANE_CONFIG_JSON) or set VENDOR_MODEL_API_URL, VENDOR_MODEL_API_KEY and VENDOR_MODEL_NAME"
  end

  @spec chat_metered(String.t(), atom(), [map()], map()) ::
          {:ok, map()} | {:error, atom(), String.t()}
  def chat_metered(job_id, profile_id, messages, opts \\ %{})
      when is_atom(profile_id) and is_list(messages) and messages != [] do
    params = %{
      "model" => Map.get(opts, :model),
      "max_tokens" => Map.get(opts, :max_tokens, @default_max_tokens),
      "temperature" => Map.get(opts, :temperature, @default_temperature),
      "routing_profile" => Map.get(opts, :routing_profile),
      "response_format" => Map.get(opts, :response_format),
      "escalation_response_format" => Map.get(opts, :escalation_response_format),
      "code_drafting" => Map.get(opts, :code_drafting, false),
      "teaching_draw" => Map.get(opts, :teaching_draw, false) == true,
      "draw_models" => Map.get(opts, :draw_models),
      "record_step" => Map.get(opts, :record_step, false) == true,
      "code_reading" => Map.get(opts, :profile_shape) == "code_reading",
      "timeout_ms" => Map.get(opts, :timeout_ms),
      "reasoning_effort" => Map.get(opts, :reasoning_effort)
    }

    call_class = Crane.VendorBudget.CallClass.normalize(Map.get(opts, :call_class, :planner))
    params = Map.put(params, "call_class", call_class)
    budget_check = Map.get(opts, :budget_check) || fn -> VendorBudget.check(call_class) end

    with {:ok, effort} <- normalize_effort(params["reasoning_effort"]),
         params = Map.put(params, "reasoning_effort", effort),
         {:ok, params} <- normalize_params(Map.put(params, "profile", profile_id)),
         params = Map.delete(params, "profile"),
         :ok <- Crane.Routing.ensure_remote_allowed(),
         {:ok, profile} <- Profiles.fetch(profile_id),
         :ok <- ProfileGrant.require(job_id, profile, %{}, shape: Map.get(opts, :profile_shape)),
         :ok <- ensure_configured(profile),
         :ok <- budget_check.() do
      run_metered(job_id, profile, messages, params)
    else
      error -> gate_error(error)
    end
  end

  def execute(%{"prompt" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_),
    do: {:error, :schema, "missing required param 'prompt'"}

  defp normalize_effort(effort) do
    case ModelRegistry.normalize_reasoning_effort(effort) do
      {:ok, _} = ok ->
        ok

      {:error, :invalid_reasoning_effort} ->
        {:error, :schema,
         "vendor_model: reasoning_effort #{inspect(effort)} is not one of " <>
           Enum.join(ModelRegistry.reasoning_effort_values(), "|")}
    end
  end

  defp resolve_profile(params) do
    case Map.get(params, "profile", "default") do
      "default" ->
        Profiles.fetch(remote_profile())

      id when is_binary(id) ->
        try do
          Profiles.fetch(String.to_existing_atom(id))
        rescue
          ArgumentError -> {:error, {:unknown_profile, id}}
        end
    end
  end

  defp ensure_configured(%{base_url: url, api_key: key})
       when is_binary(url) and url != "" and is_binary(key) and key != "",
       do: :ok

  defp ensure_configured(_), do: {:error, :not_configured}

  defp run_metered(job_id, profile, messages, params, so_pass \\ :first) do
    case do_run_metered(job_id, profile, messages, params) do
      {:error, :structured_output_withdrawn, _served, detail} when so_pass == :pinned ->
        {:error, :execution, detail}

      {:error, :structured_output_withdrawn, {profile, model}, _detail} ->
        case so_pass == :first && refusal_swap(job_id, profile, params, model) do
          peer when is_binary(peer) ->
            Logger.warning(
              "[vendor_model] #{model} refused the structured-output mode; withdrawn for this node, " <>
                "swapping to #{peer} for the schema the caller asked for"
            )

            EventLog.append("vendor:capability", "structured_output_swapped", %{
              vendor: to_string(profile.id),
              from: model,
              to: peer,
              job_id: job_id
            })

            run_metered(job_id, profile, messages, Map.put(params, "model", peer), :swapped)

          _ ->
            Logger.warning(
              "[vendor_model] #{model} refused the structured-output mode; withdrawn for this node, " <>
                "retrying the same model once without it"
            )

            run_metered(job_id, profile, messages, Map.put(params, "model", model), :pinned)
        end

      other ->
        other
    end
  end

  defp refusal_swap(job_id, profile, params, refused) do
    if is_nil(Map.get(params, "model")) and
         StructuredOutput.requested_mode(Map.get(params, "response_format")) == :json_schema do
      case unspecified_model(job_id, profile, params, :json_schema) do
        {%{id: id}, peer} when id == profile.id and peer != refused ->
          if StructuredOutput.capable_of(profile.id, peer, :json_schema), do: peer

        _ ->
          nil
      end
    end
  end

  defp do_run_metered(job_id, profile, messages, params) do
    asked_rf = Map.get(params, "response_format")
    wanted = StructuredOutput.requested_mode(asked_rf)

    {profile, requested} =
      case Map.get(params, "model") do
        nil -> unspecified_model(job_id, profile, params, wanted)
        model -> {profile, model}
      end

    defaults = Crane.Vendor.ModelTiers.call_defaults()
    max_tokens = Map.get(params, "max_tokens") || defaults.max_tokens
    temperature = Map.get(params, "temperature") || defaults.temperature
    timeout_ms = call_timeout_ms(Map.get(params, "timeout_ms"))

    with :ok <- model_named(requested),
         :ok <- profile_routable(profile, params),
         {:ok, model} <- resolve_health(profile.id, requested, params),
         effort = fit_effort(profile.id, model, params["reasoning_effort"]),
         max_tokens = ModelRegistry.wire_max_tokens(profile.id, model, max_tokens, effort),
         {:ok, priced} <- PriceBook.fetch({profile.id, model}),
         {:ok, est} <- CostGate.estimate(messages, [max_tokens: max_tokens], priced),
         {:ok, ref} <- reserve_holds(profile, est) do
      {asked_rf, wanted} = escalation_format(asked_rf, wanted, profile.id, model, params)
      {wire_rf, mode} = StructuredOutput.fit(profile.id, model, asked_rf)

      if wanted != :none and mode != wanted do
        Logger.info(
          "[vendor_model] #{model} does not honour #{wanted} (Crane.Vendor.ModelRegistry " <>
            "structured_output) — sending #{mode}"
        )
      end

      metered_call(
        job_id,
        profile,
        ref,
        est,
        priced.rate,
        model,
        max_tokens,
        temperature,
        messages,
        {wire_rf, wanted, mode, Map.get(params, "call_class", :planner)},
        timeout_ms,
        {params["reasoning_effort"], effort}
      )
    else
      {:error, :no_model} ->
        {:error, :execution,
         "no model configured for provider #{inspect(profile.id)}: refusing the model call. " <>
           "Name one with VENDOR_MODEL_NAME, or configure roles with the installer (CRANE_CONFIG_JSON)"}

      {:error, {:profile_down, info}} ->
        info = info || %{}

        {:error, :execution,
         "vendor_model: profile #{inspect(profile.id)} is down (#{Map.get(info, :cause) || "cause unknown"}, " <>
           "Crane.Vendor.ProfileHealth) — refused before the wire; it is re-tested on its own and reinstated when it answers"}

      {:error, :all_models_degraded} ->
        {:error, :execution,
         "vendor_model: #{inspect(requested)} is health-degraded and no healthy fallback is configured " <>
           "for profile #{inspect(profile.id)} (Crane.Vendor.HealthGate) — reinstatement probe pending"}

      {:error, {:unpriced_model, key}} ->
        {:error, :execution,
         "vendor_model: no PriceBook entry for #{inspect(key)} — refusing to call an unpriced model"}

      {:error, {:invalid_messages, _}} ->
        {:error, :execution, "vendor_model: could not estimate cost for the given prompt"}

      {:error, {:budget_envelope, window, retry_at}} ->
        {:error, :execution,
         "blocked by CostLedger budget envelope (window=#{inspect(window)}, retry_at=#{inspect(retry_at)})"}

      {:error, {:spend_cap, %{window: window} = d}} ->
        {:error, :execution,
         "blocked by #{inspect(profile.id)}'s spend cap (Crane.Vendor.SpendCap, window=#{window}: " <>
           "spent=#{inspect(d.spent)} held=#{inspect(d.held)} + this call ~#{d.requested} > limit=#{inspect(d.limit)} micro-USD)"}
    end
  end

  defp reserve_holds(profile, est) do
    with {:ok, ledger_ref} <- CostLedger.reserve(profile.budget_scope, est) do
      case SpendCap.reserve(profile, est) do
        {:ok, cap_token} ->
          {:ok, {ledger_ref, cap_token}}

        {:error, _} = denied ->
          CostLedger.release(ledger_ref, profile.budget_scope, :spend_cap)
          denied
      end
    end
  end

  defp settle_holds({ledger_ref, cap_token}, profile, amount, meta) do
    :ok = CostLedger.settle(ledger_ref, profile.budget_scope, amount, meta)
    SpendCap.settle(cap_token, amount)
  end

  defp release_holds({ledger_ref, cap_token}, profile, reason) do
    CostLedger.release(ledger_ref, profile.budget_scope, reason)
    SpendCap.release(cap_token)
  end

  defp escalation_format(asked_rf, :none, vendor, model, params) do
    case StructuredOutput.for_escalation(
           vendor,
           model,
           Map.get(params, "escalation_response_format")
         ) do
      nil -> {asked_rf, :none}
      rf -> {rf, StructuredOutput.requested_mode(rf)}
    end
  end

  defp escalation_format(asked_rf, wanted, _vendor, _model, _params), do: {asked_rf, wanted}

  defp fit_effort(_vendor, _model, nil), do: nil

  defp fit_effort(vendor, model, asked) do
    case ModelRegistry.fit_reasoning_effort(vendor, model, asked) do
      ^asked ->
        asked

      nil ->
        Logger.info(
          "[vendor_model] #{model} does not take reasoning_effort #{inspect(asked)} " <>
            "(Crane.Vendor.ModelRegistry reasoning_efforts) — sending none"
        )

        nil
    end
  end

  defp unspecified_model(job_id, profile, params, wanted) do
    routing_profile = Map.get(params, "routing_profile")

    record_exclude =
      if params["record_step"] == true, do: Crane.Routing.RecordStep.exclude(), else: []

    readers =
      if params["code_reading"] == true, do: Crane.Code.Readers.weights(profile.id), else: nil

    escalation = role_profile(profile, :escalation)
    drawn = draw_profile(profile, routing_profile)

    case Crane.Vendor.TierGrant.admission(job_id) do
      {:ok, admission} ->
        case escalated_model(
               job_id,
               escalation,
               admission,
               wanted,
               params["code_drafting"] == true
             ) do
          {:ok, model} ->
            {escalation, model}

          {:none, :drafting} ->
            workhorse_model(
              role_profile(profile, :stronger),
              routing_profile || :stronger,
              wanted,
              record_exclude,
              readers
            )

          :none ->
            workhorse_model(drawn, routing_profile, wanted, record_exclude, readers)
        end

      :none ->
        if params["teaching_draw"] == true do
          teaching = Crane.Routing.TeachingDraw

          restrict = &teaching.exclusions(&1, params["draw_models"])

          case escalated_model(
                 job_id,
                 escalation,
                 teaching.admission(),
                 wanted,
                 params["code_drafting"] == true,
                 restrict
               ) do
            {:ok, model} -> {escalation, model}
            _ -> workhorse_model(drawn, routing_profile, wanted, record_exclude, readers)
          end
        else
          workhorse_model(drawn, routing_profile, wanted, record_exclude, readers)
        end
    end
  end

  defp draw_profile(profile, routing_profile) do
    if Crane.Routing.model_profile(routing_profile) == :stronger,
      do: role_profile(profile, :stronger),
      else: profile
  end

  defp role_profile(profile, role) do
    case Crane.Config.Overlay.role_profile(role, profile.id) do
      id when id == profile.id ->
        profile

      id ->
        with {:ok, target} <- Profiles.fetch(id),
             :ok <- ensure_configured(target) do
          target
        else
          _ -> profile
        end
    end
  end

  defp workhorse_model(profile, routing_profile, wanted, extra_exclude \\ [], readers \\ nil) do
    model_profile = Crane.Routing.model_profile(routing_profile)

    incapable =
      incapable_models(
        profile.id,
        ModelRegistry.greenlit(:mid_tier_workhorse, profile.id),
        wanted
      ) ++ extra_exclude

    withdrawn = withdrawn_models(profile.id)
    pick = &ModelRegistry.pick(profile.id, :mid_tier_workhorse, &1)
    opts = [profile: model_profile]

    with :none <- reader_pick(pick, readers, withdrawn ++ incapable, profile.id),
         {:error, :no_models_for_tier} <-
           pick_capable(pick, Keyword.put(opts, :exclude, withdrawn), incapable),
         {:error, :no_models_for_tier} <- pick_capable(pick, opts, incapable) do
      {profile, profile.default_model}
    else
      {:ok, model} -> {profile, model}
    end
  end

  defp reader_pick(pick, %{} = readers, exclude, profile_id) when map_size(readers) > 0 do
    case pick.(weights: readers, exclude: exclude ++ degraded_models(profile_id)) do
      {:ok, _} = ok -> ok
      {:error, :no_models_for_tier} -> :none
    end
  end

  defp reader_pick(_pick, _readers, _exclude, _profile_id), do: :none
  defp pick_capable(pick, opts, []), do: pick.(opts)

  defp pick_capable(pick, opts, incapable) do
    case pick.(Keyword.update(opts, :exclude, incapable, &(&1 ++ incapable))) do
      {:ok, _} = ok -> ok
      {:error, :no_models_for_tier} -> pick.(opts)
    end
  end

  defp incapable_models(_vendor, _entries, :none), do: []

  defp incapable_models(vendor, entries, wanted) do
    for %{model: m} <- entries, not StructuredOutput.capable_of(vendor, m, wanted), do: m
  end

  defp escalated_model(
         job_id,
         profile,
         admission,
         wanted,
         drafting_hint,
         restrict \\ fn _ -> [] end
       ) do
    entries = ModelRegistry.escalation_entries(profile.id)
    incapable = incapable_models(profile.id, entries, wanted)
    restricted = restrict.(Enum.map(entries, & &1.model))
    pick = &ModelRegistry.pick_escalated(profile.id, &1)

    {drafting_excluded, why} =
      Crane.Routing.Criticality.escalation_exclusions(job_id, drafting_hint)

    detail = if why, do: %{drafting: inspect(why), excluded: drafting_excluded}, else: %{}
    withdrawn = withdrawn_models(profile.id)
    degraded = degraded_models(profile.id)

    opts = [
      exclude: withdrawn ++ degraded ++ drafting_excluded ++ restricted,
      unavailable: withdrawn ++ degraded
    ]

    with {:ok, model} <- pick_capable(pick, opts, incapable),
         {:ok, _priced} <- PriceBook.fetch({profile.id, model}) do
      detail =
        case ModelRegistry.fallback_for(profile.id, model) do
          nil -> detail
          primary -> Map.put(detail, :fallback_for, primary)
        end

      Crane.Vendor.TierGrant.note_escalated(job_id, admission, profile.id, model, detail)
      {:ok, model}
    else
      {:error, :no_models_for_tier} when why != nil ->
        Crane.Vendor.TierGrant.note_unavailable(
          job_id,
          admission,
          profile.id,
          :no_escalation_models_for_drafting
        )

        {:none, :drafting}

      {:error, :no_models_for_tier} ->
        Crane.Vendor.TierGrant.note_unavailable(
          job_id,
          admission,
          profile.id,
          :no_escalation_models
        )

        :none

      {:error, {:unpriced_model, _}} ->
        Crane.Vendor.TierGrant.note_unavailable(
          job_id,
          admission,
          profile.id,
          :unpriced_escalation_model
        )

        :none
    end
  end

  @doc false
  def degraded_models(profile_id) do
    for {{^profile_id, model}, %{status: :degraded}} <- HealthGate.status(), do: model
  catch
    :exit, reason ->
      Crane.FailSoft.record("vendor_model.degraded_models", {:exit, reason})
      []
  end

  @doc false
  def withdrawn_models(profile_id) do
    case Crane.Vendor.Catalog.drift(profile_id) do
      {:ok, %{withdrawn: withdrawn}} when is_list(withdrawn) -> withdrawn
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("vendor_model.withdrawn_models", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("vendor_model.withdrawn_models", {:exit, reason})
      []
  end

  defp metered_call(
         job_id,
         profile,
         ref,
         est,
         rate,
         model,
         max_tokens,
         temperature,
         messages,
         {wire_rf, wanted, mode, call_class},
         timeout_ms,
         efforts
       ) do
    payload =
      Wire.encode(profile, %{
        model: model,
        messages: messages,
        max_tokens: max_tokens,
        temperature: temperature,
        response_format: wire_rf,
        reasoning_effort: elem(efforts, 1)
      })

    t0 = System.monotonic_time(:millisecond)

    try do
      case dispatch_call(profile, payload, timeout_ms) do
        {:ok, status, body} when status >= 200 and status < 300 ->
          observe_profile(job_id, profile, :ok)
          elapsed = System.monotonic_time(:millisecond) - t0

          on_success(
            job_id,
            profile,
            ref,
            est,
            rate,
            model,
            max_tokens,
            elapsed,
            body,
            {wanted, mode, call_class},
            efforts
          )

        {:ok, status, body} ->
          settle_post_egress_failure(profile, ref, est)
          failure = Failure.classify(status, body)

          record_vendor_error(
            job_id,
            profile,
            model,
            "http_#{status}",
            body,
            status,
            Failure.meta(failure)
          )

          observe_profile(job_id, profile, failure.class)

          if failure.class == :model_not_capable and mode != :none do
            StructuredOutput.withdraw(profile.id, model, mode, %{
              job_id: job_id,
              status: status,
              code: failure.code,
              message: failure.message
            })

            {:error, :structured_output_withdrawn, {profile, model},
             "vendor #{profile.id} refused the structured-output mode #{mode} for #{model} " <>
               "(HTTP #{status} #{failure.code || "model_not_capable"}: #{failure.message || "no message"}); " <>
               "withdrawn for this node"}
          else
            not_capable_fallthrough(profile, model, job_id, status, failure, body)
          end

        {:error, reason} ->
          case failure_egress(reason) do
            :post_egress -> settle_post_egress_failure(profile, ref, est)
            :pre_egress -> release_holds(ref, profile, :pre_egress)
          end

          record_vendor_error(job_id, profile, model, "request_failed", reason, nil)
          observe_profile(job_id, profile, ProfileHealth.transport_signal(reason))
          {:error, failure_class(reason), "vendor API request failed: #{inspect(reason)}"}
      end
    rescue
      e ->
        release_holds(ref, profile, :crashed)
        reraise e, __STACKTRACE__
    end
  end

  defp model_named(model) when is_binary(model) and model != "", do: :ok
  defp model_named(_), do: {:error, :no_model}

  defp observe_profile("profile-health-probe-" <> _, _profile, _signal), do: :ok
  defp observe_profile(_job_id, _profile, :ignore), do: :ok
  defp observe_profile(_job_id, profile, signal), do: ProfileHealth.observe(profile.id, signal)
  defp profile_routable(_profile, %{"__health_probe__" => true}), do: :ok

  defp profile_routable(profile, _params) do
    if ProfileHealth.routable?(profile.id) do
      :ok
    else
      {:error, {:profile_down, ProfileHealth.down_info(profile.id)}}
    end
  end

  defp record_vendor_error(job_id, profile, model, kind, raw, status, extra \\ %{}) do
    Crane.Connectors.ErrorLog.record(
      "vendor",
      kind,
      raw,
      Map.merge(extra, %{
        job_id: job_id,
        profile: Map.get(profile, :id) || Map.get(profile, :name),
        model: model,
        status: status
      })
    )
  rescue
    _ -> :ok
  end

  defp record_model_gone(profile_id, model) do
    result = if model in withdrawn_models(profile_id), do: :gone, else: :broken
    HealthGate.record_result(profile_id, model, result)
  end

  defp not_capable_fallthrough(profile, model, job_id, status, failure, body) do
    if failure.class == :model_not_found, do: record_model_gone(profile.id, model)

    if failure.class == :billing_exhausted,
      do: BillingAlert.observe(profile.id, model, job_id, status, failure)

    Failure.wait(failure)
    {:error, Failure.failure_class(failure), Failure.describe(failure, body, profile.id)}
  end

  defp on_success(
         job_id,
         profile,
         ref,
         est,
         rate,
         model,
         max_tokens,
         elapsed_ms,
         body,
         {wanted, mode, call_class},
         efforts
       ) do
    case Wire.decode(Wire.shape(profile), body) do
      {:ok,
       %{"choices" => [%{"message" => %{"content" => content} = message} = choice | _]} = result} ->
        content = effective_content(content, message)
        HealthGate.record_result(profile.id, model, HealthGate.classify_content(content))

        usage = Usage.extract(profile, result, max_tokens: max_tokens)
        settlement = CostGate.settle_amount(usage, rate, est)
        :ok = settle_holds(ref, profile, settlement, %{model: model, profile: profile.id})

        tokens = usage.output_tokens || 0
        prompt_tokens = usage.input_tokens || 0
        cache = prompt_cache_telemetry(result)
        reasoning = reasoning_tokens(result)

        EventLog.append(
          "job:#{job_id}",
          "vendor_llm_call",
          %{
            model: model,
            profile: profile.id,
            tokens: tokens,
            prompt_tokens: prompt_tokens,
            cached_tokens: cache.cached_tokens,
            cached_tokens_field: cache.field,
            usage_keys: cache.usage_keys,
            elapsed_ms: elapsed_ms,
            max_tokens: max_tokens,
            finish_reason: choice["finish_reason"],
            class: call_class,
            reasoning_tokens: reasoning,
            micro_usd: settlement,
            settled_from: usage.source,
            provider_id: served_provider(result)
          }
          |> put_structured_output(wanted, mode)
          |> put_reasoning_effort(efforts)
          |> put_reasoning_tail_repeat(choice["finish_reason"], message)
        )

        Logger.info("[vendor_model] #{model} | #{tokens} tokens | #{elapsed_ms}ms elapsed")

        {:ok,
         %{
           content: content || "",
           model: model,
           tokens: tokens,
           prompt_tokens: prompt_tokens,
           cached_tokens: cache.cached_tokens,
           elapsed_ms: elapsed_ms,
           finish_reason: choice["finish_reason"],
           response_mode: mode,
           reasoning_effort: elem(efforts, 1),
           reasoning_tokens: reasoning,
           micro_usd: settlement
         }}

      {:ok, %{"error" => error}} ->
        settle_post_egress_failure(profile, ref, est)
        record_vendor_error(job_id, profile, model, "error_response", error, 200)
        {:error, :execution, "vendor API error response: #{inspect(error)}"}

      {:error, reason} ->
        settle_post_egress_failure(profile, ref, est)

        record_vendor_error(
          job_id,
          profile,
          model,
          "undecodable_json",
          %{"reason" => inspect(reason), "body" => body},
          200
        )

        {:error, :execution, "vendor API returned undecodable JSON: #{inspect(reason)}"}
    end
  end

  @doc false
  def served_provider(%{"environment_impact" => %{"provider_id" => id}}) when is_binary(id),
    do: id

  def served_provider(_result), do: nil

  @cached_token_paths [
    ["prompt_tokens_details", "cached_tokens"],
    ["cache_read_input_tokens"],
    ["prompt_cache_hit_tokens"]
  ]

  @doc false
  def prompt_cache_telemetry(result) when is_map(result) do
    case result["usage"] do
      usage when is_map(usage) ->
        found =
          Enum.find_value(@cached_token_paths, fn path ->
            case get_in(usage, path) do
              n when is_integer(n) and n >= 0 -> {n, Enum.join(path, ".")}
              _ -> nil
            end
          end)

        {cached, field} = found || {nil, nil}

        %{
          cached_tokens: cached,
          field: field,
          usage_keys: usage |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
        }

      _ ->
        %{cached_tokens: nil, field: nil, usage_keys: []}
    end
  rescue
    _ -> %{cached_tokens: nil, field: nil, usage_keys: []}
  end

  def prompt_cache_telemetry(_), do: %{cached_tokens: nil, field: nil, usage_keys: []}

  @doc false
  def reasoning_tokens(%{"usage" => usage}) when is_map(usage) do
    [get_in(usage, ["completion_tokens_details", "reasoning_tokens"]), usage["reasoning_tokens"]]
    |> Enum.find(&(is_integer(&1) and &1 >= 0))
  rescue
    _ -> nil
  end

  def reasoning_tokens(_), do: nil

  defp effective_content(content, message) do
    reasoning = message["reasoning_content"]

    if blank?(content) and is_binary(reasoning) and not blank?(reasoning) do
      Logger.info("[vendor_model] blank content — falling back to reasoning_content channel")
      reasoning
    else
      content
    end
  end

  defp blank?(nil), do: true
  defp blank?(s) when is_binary(s), do: String.trim(s) == ""

  defp settle_post_egress_failure(profile, ref, est) do
    settlement = CostGate.failure_settlement(est, profile.failure_billing, false)
    settle_holds(ref, profile, settlement, %{profile: profile.id})
  end

  @doc false
  def failure_egress({:broker_error, kind, _}) when kind in ["upstream_dropped", "timeout"],
    do: :post_egress

  def failure_egress(_reason), do: :pre_egress

  @doc false
  def failure_class({:broker_error, "timeout", _}), do: :timeout
  def failure_class(_reason), do: :execution

  @doc false
  defdelegate model_not_found?(status, body), to: Failure
  defp resolve_health(_profile_id, model, %{"__health_probe__" => true}), do: {:ok, model}

  defp resolve_health(profile_id, model, _params) do
    case HealthGate.resolve_model(profile_id, model) do
      {:ok, ^model} ->
        {:ok, model}

      _substituted ->
        HealthGate.resolve_model_excluding(profile_id, model, withdrawn_models(profile_id))
    end
  catch
    :exit, _ -> {:ok, model}
  end

  defp dispatch_call(profile, payload, _timeout_ms), do: dispatch_call(profile, payload)
  defp call_timeout_ms(ms) when is_integer(ms) and ms > 0, do: ms
  defp call_timeout_ms(_), do: @default_timeout_ms
  defp put_reasoning_effort(data, {nil, _sent}), do: data

  defp put_reasoning_effort(data, {asked, sent}),
    do: Map.merge(data, %{reasoning_effort_requested: asked, reasoning_effort: sent})

  @doc false
  def put_reasoning_tail_repeat(data, "length", %{"reasoning_content" => text})
      when is_binary(text) do
    case Crane.Vendor.ReasoningLoop.tail_repeat(text) do
      nil ->
        data

      score ->
        Map.merge(data, %{
          reasoning_tail_repeat: score,
          reasoning_looped: Crane.Vendor.ReasoningLoop.looping?(score)
        })
    end
  rescue
    _ -> data
  end

  def put_reasoning_tail_repeat(data, _finish, _msg), do: data

  defp put_structured_output(data, :none, _mode), do: data

  defp put_structured_output(data, wanted, mode),
    do: Map.merge(data, %{response_mode_requested: wanted, response_mode: mode})

  defp dispatch_call(profile, payload) do
    case http_post_fn() do
      fun when is_function(fun, 4) ->
        fun.(profile.base_url, profile.api_key, payload, request_headers(profile))

      fun ->
        fun.(profile.base_url, profile.api_key, payload)
    end
  end

  @anthropic_version "2023-06-01"

  @doc "The credential headers a request on `profile`'s wire carries."
  @spec request_headers(map()) :: [{String.t(), String.t()}]
  def request_headers(profile) do
    key = profile.api_key || ""

    case Wire.shape(profile) do
      :anthropic -> [{"x-api-key", key}, {"anthropic-version", @anthropic_version}]
      _ -> [{"authorization", "Bearer " <> key}]
    end
  end

  defp default_http_post(url, _api_key, payload, headers) do
    headers =
      [{~c"content-type", ~c"application/json"}] ++
        Enum.map(headers, fn {k, v} -> {String.to_charlist(k), String.to_charlist(v)} end)

    body = Jason.encode!(payload)

    :inets.start()

    case :httpc.request(
           :post,
           {String.to_charlist(url), headers, ~c"application/json", body},
           [{:timeout, @default_timeout_ms}, {:connect_timeout, 5_000}],
           [{:body_format, :binary}]
         ) do
      {:ok, {{_, status, _}, _hdrs, resp_body}} -> {:ok, status, resp_body}
      {:error, reason} -> {:error, {:httpc, reason}}
    end
  end

  defp http_post_fn, do: Application.get_env(:crane, :vendor_model_http_fn, &default_http_post/4)
end
