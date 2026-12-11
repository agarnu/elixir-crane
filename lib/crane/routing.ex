# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Routing do
  @moduledoc """
  Chooses which backend serves planner completions: the local backend or a remote vendor
  profile. The effective routing mode comes from a runtime override, then application config,
  and otherwise is inferred from what is currently reachable. Local reachability is probed
  over TCP and remote readiness is resolved through health checks and price lookup, with both
  cached in a snapshot that expires after a configurable TTL. In hybrid mode a score
  comparison picks the route, using a preference setting and a cost penalty. In both mode the
  choice is delegated to allocation, which keeps a job on its previous route when possible and
  logs route changes to the event log. The module also reports posture, including degraded
  reasons, and can reset its state.

  - effective_mode/0 and set_mode/1 read and change the routing mode; runtime settings
    override config.
  - decide/3 returns {:local, model}, {:remote, profile, model}, or an error for the :planner
    scope.
  - availability/0 and refresh/0 read and rebuild the cached backend snapshot.
  - set_preference/1 selects neutral, prefer_local, or prefer_remote scoring.
  - posture/0 reports mode, backend state, and degraded reasons.
  """

  require Logger

  alias Crane.Routing.Feedback
  alias Crane.Vendor.{HealthGate, PriceBook, Profiles}

  @modes [:local_only, :hybrid, :remote_only, :both]
  @switch_positions [:local_only, :remote_only, :both]
  @preferences [:neutral, :prefer_local, :prefer_remote]

  @availability_key {__MODULE__, :availability}
  @preference_key {__MODULE__, :preference}
  @runtime_mode_key {__MODULE__, :runtime_mode}

  @local_base 100
  @remote_base 90
  @preference_multiplier 4
  @max_cost_penalty 20

  @probe_timeout_ms 2_000
  @default_availability_ttl_ms 60_000

  @spec effective_mode() :: :local_only | :hybrid | :remote_only | :both | :unavailable
  def effective_mode do
    case explicit_mode() do
      nil -> inferred_mode()
      mode -> mode
    end
  end

  @spec explicit_mode() :: :local_only | :hybrid | :remote_only | :both | nil
  def explicit_mode do
    case :persistent_term.get(@runtime_mode_key, nil) ||
           Application.get_env(:crane, :routing_mode) do
      nil ->
        nil

      mode when mode in @modes ->
        mode

      other ->
        Logger.warning(
          "[routing] invalid :routing_mode #{inspect(other)} — ignoring (valid: #{inspect(@modes)})"
        )

        nil
    end
  end

  @spec mode_source() :: :runtime | :config | nil
  def mode_source do
    cond do
      :persistent_term.get(@runtime_mode_key, nil) != nil -> :runtime
      explicit_mode() != nil -> :config
      true -> nil
    end
  end

  @spec switch_positions() :: [atom()]
  def switch_positions, do: @switch_positions

  @spec set_mode(atom()) :: :ok | {:error, {:invalid_mode, term()}}
  def set_mode(mode) when mode in @switch_positions do
    previous = explicit_mode()
    :persistent_term.put(@runtime_mode_key, mode)
    Logger.warning("[routing] mode switched at runtime: #{inspect(previous)} → #{inspect(mode)}")
    Crane.EventLog.append("routing:mode", "set", %{from: previous, to: mode, source: :runtime})
    :ok
  end

  def set_mode(other), do: {:error, {:invalid_mode, other}}

  @spec clear_mode() :: :ok
  def clear_mode do
    :persistent_term.erase(@runtime_mode_key)
    :ok
  end

  @doc "True when the effective routing mode sends work to the local backend at all."
  @spec uses_local_backend?() :: boolean()
  def uses_local_backend?, do: effective_mode() in [:local_only, :hybrid, :both]

  @spec degrades?() :: boolean()
  def degrades?, do: effective_mode() in [:hybrid, :both]

  @spec preference() :: :neutral | :prefer_local | :prefer_remote
  def preference do
    :persistent_term.get(
      @preference_key,
      Application.get_env(:crane, :routing_preference, :neutral)
    )
  end

  @spec set_preference(:neutral | :prefer_local | :prefer_remote) :: :ok
  def set_preference(pref) when pref in @preferences do
    :persistent_term.put(@preference_key, pref)
    :ok
  end

  @spec profiles() :: %{atom() => map()}
  def profiles do
    %{stronger: %{preference: :prefer_remote, model_profile: :stronger}}
  end

  @spec parse_profile(term()) :: atom() | nil
  def parse_profile(name) when is_atom(name) and not is_nil(name) do
    if Map.has_key?(profiles(), name), do: name, else: nil
  end

  def parse_profile(name) when is_binary(name) do
    Enum.find_value(profiles(), fn {known, _} ->
      if Atom.to_string(known) == name, do: known
    end)
  end

  def parse_profile(_), do: nil

  @spec model_profile(term()) :: atom() | nil
  def model_profile(name) do
    case parse_profile(name) do
      nil -> nil
      profile -> get_in(profiles(), [profile, :model_profile])
    end
  end

  @spec decide(:planner, atom() | String.t() | nil, keyword()) ::
          {:local, String.t()} | {:remote, atom(), String.t()} | {:error, term()}
  def decide(scope, routing_profile \\ nil, opts \\ [])

  def decide(:planner, routing_profile, opts) do
    avail = availability()

    case effective_mode() do
      :local_only ->
        if avail.local, do: {:local, local_model()}, else: {:error, :local_backend_unavailable}

      :remote_only ->
        case avail.remote do
          {:ok, profile_id, model} -> {:remote, profile_id, model}
          {:error, :not_configured} -> {:error, :no_provider_configured}
          {:error, reason} -> {:error, reason}
        end

      :hybrid ->
        decide_hybrid(avail, parse_profile(routing_profile))

      :both ->
        decide_both(avail, parse_profile(routing_profile), opts)

      :unavailable ->
        {:error, :no_llm_backend_available}
    end
  end

  defp decide_hybrid(avail, profile) do
    case {avail.local, avail.remote} do
      {true, {:ok, profile_id, model}} ->
        remote = remote_score(avail.remote_rate, Feedback.lookup(profile_id, model), profile)

        if remote > local_score(profile) do
          {:remote, profile_id, model}
        else
          {:local, local_model()}
        end

      {true, _} ->
        {:local, local_model()}

      {false, {:ok, profile_id, model}} ->
        {:remote, profile_id, model}

      _ ->
        {:error, :no_llm_backend_available}
    end
  end

  defp decide_both(avail, profile, opts) do
    job_id = Keyword.get(opts, :job_id)
    job_id = if is_binary(job_id) and job_id != "", do: job_id, else: nil
    sticky = Crane.Routing.Allocation.sticky(job_id)
    signals = allocation_signals(job_id)
    params = Crane.ResourceBudget.params()

    ctx = %{
      local?: avail.local,
      remote?: match?({:ok, _, _}, avail.remote),
      stronger?: profile == :stronger,
      prompt_tokens: Keyword.get(opts, :prompt_tokens),
      local_max_prompt_tokens: Crane.LlmPrompt.budget(:local).max_prompt_tokens,
      sticky: sticky,
      signals: signals,
      params: params
    }

    case Crane.Routing.Allocation.allocate(ctx) do
      {:error, _} = err ->
        err

      {route, reason} ->
        if job_id do
          Crane.Routing.Allocation.remember(job_id, route)

          if sticky != route do
            Crane.EventLog.append(
              "routing:allocation",
              if(sticky, do: "moved", else: "allocated"),
              %{
                job_id: job_id,
                route: route,
                reason: reason,
                from: sticky,
                signals: signals,
                contended_at: Map.get(params, :contended_at)
              }
            )
          end
        end

        case {route, avail.remote} do
          {:remote, {:ok, profile_id, model}} -> {:remote, profile_id, model}
          {:local, _} -> {:local, local_model()}
        end
    end
  end

  defp allocation_signals(job_id) do
    fun =
      Application.get_env(:crane, :routing_allocation_signals_fn, &Crane.ResourceBudget.signals/0)

    %{active_jobs: active} = signals = fun.()
    own = if job_id, do: 1, else: 0
    %{signals | active_jobs: max(active - own, 0)}
  end

  @spec ensure_remote_allowed() :: :ok | {:error, :remote_routing_disallowed}
  def ensure_remote_allowed do
    if explicit_mode() == :local_only, do: {:error, :remote_routing_disallowed}, else: :ok
  end

  @doc false
  def local_score(profile \\ nil) do
    @local_base * multiplier(:prefer_local, profile)
  end

  @doc false
  def remote_score(rate, feedback \\ nil, profile \\ nil) do
    @remote_base * multiplier(:prefer_remote, profile) - cost_penalty(rate) -
      Feedback.penalty(feedback)
  end

  defp multiplier(pref, profile),
    do: if(effective_preference(profile) == pref, do: @preference_multiplier, else: 1)

  @doc false
  def effective_preference(profile \\ nil) do
    case parse_profile(profile) do
      nil -> preference()
      known -> Map.fetch!(profiles(), known) |> Map.get(:preference, preference())
    end
  end

  @doc false
  def scoring_margins do
    max_bonus = Feedback.max_bonus()
    max_penalty = @max_cost_penalty + Feedback.max_penalty()

    local_at = fn pref ->
      @local_base * if(pref == :prefer_local, do: @preference_multiplier, else: 1)
    end

    remote_base_at = fn pref ->
      @remote_base * if(pref == :prefer_remote, do: @preference_multiplier, else: 1)
    end

    guarantee_margins = %{
      prefer_local: local_at.(:prefer_local) - (remote_base_at.(:prefer_local) + max_bonus),
      prefer_remote: remote_base_at.(:prefer_remote) - max_penalty - local_at.(:prefer_remote)
    }

    neutral_contestable_range = %{
      remote_best_case: remote_base_at.(:neutral) + max_bonus - local_at.(:neutral),
      remote_worst_case: remote_base_at.(:neutral) - max_penalty - local_at.(:neutral)
    }

    %{
      max_bonus: max_bonus,
      max_penalty: max_penalty,
      guarantee_margins: guarantee_margins,
      neutral_contestable_range: neutral_contestable_range
    }
  end

  @doc false
  def cost_penalty(nil), do: @max_cost_penalty

  def cost_penalty(%{output_micro_usd_per_tok: out}) do
    min(@max_cost_penalty, div(out, 10))
  end

  @spec availability() :: %{
          local: boolean(),
          remote: term(),
          remote_rate: map() | nil,
          computed_at_ms: integer()
        }
  def availability do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@availability_key, nil) do
      %{computed_at_ms: at} = snapshot when now - at < 0 ->
        _ = snapshot
        refresh()

      %{computed_at_ms: at} = snapshot ->
        if now - at < availability_ttl_ms(), do: snapshot, else: refresh()

      _ ->
        refresh()
    end
  end

  @spec refresh() :: map()
  def refresh do
    snapshot = %{
      local: explicit_mode() != :remote_only and local_available?(),
      remote: remote_backend(),
      remote_rate: nil,
      computed_at_ms: System.monotonic_time(:millisecond)
    }

    snapshot =
      case snapshot.remote do
        {:ok, profile_id, model} ->
          case PriceBook.fetch({profile_id, model}) do
            {:ok, %{rate: rate}} -> %{snapshot | remote_rate: rate}
            _ -> snapshot
          end

        _ ->
          snapshot
      end

    :persistent_term.put(@availability_key, snapshot)
    snapshot
  end

  @spec reset() :: :ok
  def reset do
    :persistent_term.erase(@availability_key)
    :persistent_term.erase(@preference_key)
    :persistent_term.erase(@runtime_mode_key)
    Feedback.reset()
    :ok
  end

  @spec posture() :: map()
  def posture do
    avail = availability()
    mode = effective_mode()
    explicit = explicit_mode()

    local =
      case Crane.LocalBackends.fetch(:llamacpp) do
        {:ok, backend} ->
          %{configured: true, host: backend.host, port: backend.port, reachable: avail.local}

        {:error, reason} ->
          %{configured: false, host: nil, port: nil, reachable: false, reason: inspect(reason)}
      end

    remote =
      case avail.remote do
        {:ok, profile_id, model} ->
          %{available: true, profile: profile_id, model: model}

        {:error, reason} ->
          %{
            available: false,
            profile: Application.get_env(:crane, :routing_remote_profile, :default),
            model: nil,
            reason: inspect(reason)
          }
      end

    %{
      mode: mode,
      mode_source: if(explicit, do: :explicit, else: :inferred),
      set_by: mode_source(),
      switch_positions: @switch_positions,
      preference: preference(),
      local: local,
      remote: remote,
      probed_ms_ago: System.monotonic_time(:millisecond) - avail.computed_at_ms,
      degraded: degraded_reasons(explicit, local, remote)
    }
  end

  defp degraded_reasons(explicit, local, remote) do
    local_down =
      local.configured and not local.reachable and explicit != :remote_only

    remote_down = not remote.available and explicit != :local_only

    []
    |> then(fn acc ->
      if local_down do
        [
          "local_backend_unreachable (#{local.host}:#{local.port}) — every " <>
            "Crane.LlmAdapter path is failing; routed completions are on the vendor"
          | acc
        ]
      else
        acc
      end
    end)
    |> then(fn acc ->
      if remote_down do
        ["remote_backend_unavailable (profile #{remote.profile}: #{remote.reason})" | acc]
      else
        acc
      end
    end)
    |> then(fn acc ->
      if local_down and remote_down,
        do: [
          "no_llm_backend_available — deliberation and every tool-free completion will fail" | acc
        ],
        else: acc
    end)
  end

  defp inferred_mode do
    avail = availability()

    case {avail.local, avail.remote} do
      {true, {:ok, _, _}} -> :hybrid
      {true, _} -> :local_only
      {false, {:ok, _, _}} -> :remote_only
      _ -> :unavailable
    end
  end

  @doc false
  def local_available? do
    case Crane.LocalBackends.fetch(:llamacpp) do
      {:ok, backend} ->
        if Application.get_env(:crane, :routing_probe_local, true) do
          probe_fn().(backend.host, backend.port)
        else
          true
        end

      {:error, _} ->
        false
    end
  end

  defp probe_fn,
    do: Application.get_env(:crane, :routing_local_probe_fn, &default_tcp_probe/2)

  defp default_tcp_probe(host, port) do
    case :gen_tcp.connect(
           String.to_charlist(host),
           port,
           [:binary, active: false],
           @probe_timeout_ms
         ) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        true

      {:error, reason} ->
        Logger.debug(
          "[routing] local llamacpp probe failed (#{host}:#{port}): #{inspect(reason)}"
        )

        false
    end
  end

  defp remote_backend do
    profile_id = Application.get_env(:crane, :routing_remote_profile, :default)

    with {:ok, profile} <- Profiles.fetch(profile_id),
         :ok <- configured(profile),
         :ok <- profile_up(profile_id),
         {:ok, resolved} <-
           resolve_health(profile_id, configured_default(profile_id, profile.default_model)),
         {:ok, _} <- PriceBook.fetch({profile_id, resolved}) do
      {:ok, profile_id, resolved}
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp configured(%{base_url: url, api_key: key, default_model: model})
       when is_binary(url) and url != "" and is_binary(key) and key != "" and
              is_binary(model) and model != "",
       do: :ok

  defp configured(_), do: {:error, :not_configured}

  defp resolve_health(profile_id, model) do
    case HealthGate.resolve_model(profile_id, model) do
      {:ok, ^model} ->
        {:ok, model}

      _substituted ->
        HealthGate.resolve_model_excluding(
          profile_id,
          model,
          Crane.Tools.VendorModel.withdrawn_models(profile_id)
        )
    end
  catch
    :exit, _ -> {:ok, model}
  end

  defp configured_default(profile_id, default) do
    substitutes =
      Application.get_env(:crane, Crane.Vendor.HealthGate, [])
      |> Keyword.get(:fallback_order, %{})
      |> Map.get(profile_id, [])

    case Crane.Vendor.Availability.configured(profile_id, default, substitutes) do
      {model, nil} ->
        model

      {model, reason} ->
        Logger.info(
          "[routing] #{profile_id} default_model #{default} is #{reason}; using #{model}"
        )

        model
    end
  end

  defp profile_up(profile_id) do
    if Crane.Vendor.ProfileHealth.routable?(profile_id),
      do: :ok,
      else:
        {:error,
         {:profile_down, Map.get(Crane.Vendor.ProfileHealth.down_info(profile_id) || %{}, :cause)}}
  end

  defp local_model, do: Application.get_env(:crane, :routing_local_model, "local")

  defp availability_ttl_ms,
    do: Application.get_env(:crane, :routing_availability_ttl_ms, @default_availability_ttl_ms)
end
