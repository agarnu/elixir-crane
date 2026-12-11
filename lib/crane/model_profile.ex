# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ModelProfile do
  @moduledoc """
  Holds the static table of model profiles the system can call, keyed by model name. Each
  profile names a backend, optional context size and vision support, and per-task sampling
  settings (thinking budget, temperature, max tokens) with a default. It resolves a model's
  connection through the local backends registry, lists profiles, and builds the ordered
  vision chain from application configuration. It also caps requested output tokens to fit a
  context window and picks vision-capable vendor models from that chain.
  - get/1 and params_for/2 return a profile or per-task settings, falling back to defaults.
  - connection/1 resolves host and port, with a profile port taking precedence.
  - vision_models/2 orders vision-capable vendor models, preferring those not marked
    unavailable.
  - cap_max_tokens/3 limits output tokens to the room left after the prompt.
  """

  @profiles %{
    "local" => %{
      name: "local",
      backend: :llamacpp,
      n_ctx: 16_384,
      tool_call: %{thinking_budget: 100, temperature: 0.3, max_tokens: 9_420},
      reasoning: %{thinking_budget: 200, temperature: 0.5, max_tokens: 9_420},
      generation: %{thinking_budget: nil, temperature: 0.7, max_tokens: 9_420},
      done: %{thinking_budget: 50, temperature: 0.2, max_tokens: 9_420},
      default: %{thinking_budget: 100, temperature: 0.3, max_tokens: 9_420},
      format: "Content-only",
      stop: [],
      notes:
        "Local llama.cpp server (Crane.LocalBackends :llamacpp). Set a thinking budget for " <>
          "reasoning models, or they can spend the whole output allowance on reasoning."
    },
    "local-vision" => %{
      name: "local-vision",
      backend: :llamacpp,
      port: 8080,
      vision: true,
      tool_call: %{thinking_budget: 10, temperature: 0.3, max_tokens: 200},
      reasoning: %{thinking_budget: 100, temperature: 0.5, max_tokens: 500},
      generation: %{thinking_budget: nil, temperature: 0.7, max_tokens: 1000},
      done: %{thinking_budget: 5, temperature: 0.2, max_tokens: 100},
      default: %{thinking_budget: 10, temperature: 0.3, max_tokens: 300},
      format: "Content-only",
      stop: [],
      notes:
        "A vision-capable local llama.cpp server on its own port. Used only when the routing " <>
          "mode allows local backends and the server answers."
    },
    "vision-remote" => %{
      name: "vision-remote",
      backend: :vendor_api,
      vision: true,
      tool_call: %{thinking_budget: nil, temperature: 0.3, max_tokens: 200},
      reasoning: %{thinking_budget: nil, temperature: 0.5, max_tokens: 500},
      generation: %{thinking_budget: nil, temperature: 0.7, max_tokens: 1000},
      done: %{thinking_budget: nil, temperature: 0.2, max_tokens: 100},
      default: %{thinking_budget: nil, temperature: 0.3, max_tokens: 300},
      format: "Content-only",
      stop: [],
      notes:
        "Image input through the configured vision role (the :vision_chain setting, a list of " <>
          "{provider, model}). Metered like every provider call. A reasoning model needs a " <>
          "max_tokens large enough for its reasoning, or it answers with empty content."
    }
  }

  @spec get(String.t()) :: map() | nil
  def get(model_name), do: Map.get(@profiles, model_name)

  @spec params_for(String.t(), atom()) :: map()
  def params_for(model_name, task_type \\ :default) do
    case Map.get(@profiles, model_name) do
      nil ->
        %{thinking_budget: 10, temperature: 0.3, max_tokens: 300}

      profile ->
        Map.get(profile, task_type, profile.default)
    end
  end

  @spec connection(String.t()) :: %{
          host: String.t() | nil,
          port: integer() | nil,
          backend: atom()
        }
  def connection(model_name) do
    profile = Map.get(@profiles, model_name) || %{backend: :llamacpp}
    backend = Map.get(profile, :backend, :llamacpp)

    case Crane.LocalBackends.fetch(backend) do
      {:ok, be} ->
        %{host: be.host, port: Map.get(profile, :port) || be.port, backend: backend}

      {:error, {:unknown_backend, _}} ->
        %{host: Map.get(profile, :host), port: Map.get(profile, :port), backend: backend}
    end
  end

  @spec list() :: [String.t()]
  def list, do: Map.keys(@profiles)

  @spec vision_profiles() :: [String.t()]
  def vision_profiles do
    @profiles
    |> Enum.filter(fn {_name, profile} -> Map.get(profile, :vision, false) end)
    |> Enum.sort_by(fn {name, profile} ->
      {if(Map.get(profile, :backend) == :llamacpp, do: 0, else: 1), name}
    end)
    |> Enum.map(fn {name, _} -> name end)
  end

  @doc "The configured vision chain: `{provider, model}` pairs, tried in order."
  @spec vision_chain() :: [{atom(), String.t()}]
  def vision_chain do
    case Application.get_env(:crane, :vision_chain, []) do
      list when is_list(list) -> for {p, m} <- list, is_atom(p) and is_binary(m), do: {p, m}
      _ -> []
    end
  end

  @spec vendor_spec(String.t()) :: {:ok, %{profile: atom(), model: String.t()}} | :error
  def vendor_spec(model_name) do
    with %{backend: :vendor_api} <- Map.get(@profiles, model_name),
         [{profile, model} | _] <- vision_chain() do
      {:ok, %{profile: profile, model: model}}
    else
      _ -> :error
    end
  end

  @spec vision_capable_vendor_model?(atom(), String.t()) :: boolean()
  def vision_capable_vendor_model?(profile, model) when is_atom(profile) and is_binary(model) do
    {profile, model} in vision_chain() or
      Enum.any?(
        Crane.Vendor.ModelRegistry.greenlit(:vision_analysis, profile),
        &(&1.model == model)
      )
  end

  def vision_capable_vendor_model?(_profile, _model), do: false

  @spec vision_models(String.t(), keyword()) ::
          {:ok, %{profile: atom() | nil, models: [String.t()], chain: [{atom(), String.t()}]}}
          | :error
  def vision_models(model_name, opts \\ []) do
    case Map.get(@profiles, model_name) do
      %{backend: :vendor_api} ->
        chain =
          vision_chain()
          |> Enum.uniq()
          |> Enum.filter(fn {p, m} -> vision_capable_vendor_model?(p, m) end)
          |> then(&if(Keyword.get(opts, :prefer, true), do: prefer_available(&1), else: &1))

        profile =
          case chain do
            [{p, _} | _] -> p
            [] -> nil
          end

        {:ok, %{profile: profile, models: Enum.map(chain, &elem(&1, 1)), chain: chain}}

      _ ->
        :error
    end
  end

  defp prefer_available(chain) do
    {ok, demoted} =
      Enum.split_with(chain, fn {p, m} ->
        not Map.has_key?(Crane.Vendor.Availability.unavailable(p), m)
      end)

    ok ++ demoted
  end

  @min_capped_max_tokens 256

  @spec cap_max_tokens(String.t(), non_neg_integer(), pos_integer()) :: pos_integer()
  def cap_max_tokens(model_name, prompt_tokens, requested_max_tokens) do
    case Map.get(@profiles, model_name, %{}) |> Map.get(:n_ctx) do
      nil ->
        requested_max_tokens

      n_ctx ->
        available = n_ctx - prompt_tokens - 200
        requested_max_tokens |> min(available) |> max(@min_capped_max_tokens)
    end
  end
end
