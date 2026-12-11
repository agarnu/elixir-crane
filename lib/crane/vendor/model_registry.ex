# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.ModelRegistry.Entry do
  @moduledoc """
  This module is the registry of model entries used by the vendor layer. Each entry records
  its vendor, status, tiers, and capability data such as structured output modes, reasoning
  support, reasoning effort values, and task fit. It merges a built-in entry list with extra
  entries from application config. It also performs weighted random model selection per tier
  and for escalation, honoring exclusions and fallback replacements, and it computes request
  token budgets and normalizes reasoning effort values.
  - all/0 returns every entry, including configured extras
  - greenlit/2 lists approved entries for a tier, optionally filtered by vendor
  - pick/3 chooses a weighted model for a tier while skipping excluded models
  - pick_escalated/2 chooses an escalation model with fallback exclusions applied
  - wire_max_tokens/4 adds a reasoning allowance to the requested token count
  """
  @enforce_keys [:vendor, :model, :status, :tiers]
  defstruct [
    :vendor,
    :model,
    :status,
    :tiers,
    :pricing,
    :decided,
    benchmarks: [],
    structured_output: nil,
    reasoning: nil,
    reasoning_allowance: nil,
    reasoning_efforts: nil,
    task_fit: [],
    fallback_for: nil,
    notes: nil
  ]
end

defmodule Crane.Vendor.ModelRegistry do
  @moduledoc false

  alias Crane.Vendor.ModelRegistry.Entry

  @type tier :: atom()
  @type entry :: %Entry{}
  @entries []

  @spec all() :: [entry()]
  def all do
    extra =
      config()
      |> Keyword.get(:extra_entries, [])
      |> Enum.map(&struct!(Entry, &1))

    @entries ++ extra
  end

  @spec approved_models() :: [String.t()]
  def approved_models do
    greenlit = all() |> Enum.filter(&(&1.status == :greenlit)) |> Enum.map(& &1.model)

    defaults =
      Crane.Vendor.Profiles.configured_ids()
      |> Enum.flat_map(fn id ->
        case Crane.Vendor.Profiles.fetch(id) do
          {:ok, %{default_model: m}} when is_binary(m) and m != "" -> [m]
          _ -> []
        end
      end)

    (greenlit ++ defaults) |> Enum.uniq() |> Enum.sort()
  end

  @spec fetch(atom(), String.t()) :: {:ok, entry()} | {:error, :not_registered}
  def fetch(vendor, model) do
    case Enum.find(all(), &(&1.vendor == vendor and &1.model == model)) do
      nil -> {:error, :not_registered}
      entry -> {:ok, entry}
    end
  end

  @spec greenlit(tier(), atom() | nil) :: [entry()]
  def greenlit(tier, vendor \\ nil) do
    Enum.filter(all(), fn e ->
      e.status == :greenlit and tier in e.tiers and (vendor == nil or e.vendor == vendor)
    end)
  end

  @spec tier_weights(atom(), tier(), atom() | nil) :: [{String.t(), pos_integer()}]
  def tier_weights(vendor, tier, profile \\ nil) do
    weights = effective_weights(vendor, tier, profile)

    for %Entry{model: model} <- greenlit(tier, vendor) do
      {model, Map.get(weights, model, 1)}
    end
  end

  defp effective_weights(vendor, tier, nil), do: base_weights(vendor, tier)

  defp effective_weights(vendor, tier, profile) do
    alias Crane.Vendor.ModelTiers

    configured =
      config() |> Keyword.get(:profile_tier_weights, %{}) |> Map.get({profile, vendor, tier})

    cond do
      is_map(configured) ->
        configured

      ModelTiers.tier_id(tier, profile) != ModelTiers.tier_id(tier, nil) ->
        ModelTiers.current_weights(vendor, tier, profile)

      true ->
        base_weights(vendor, tier)
    end
  end

  defp base_weights(vendor, tier) do
    case config() |> Keyword.get(:tier_weights, %{}) |> Map.get({vendor, tier}) do
      weights when is_map(weights) -> weights
      _ -> Crane.Vendor.ModelTiers.current_weights(vendor, tier, nil)
    end
  end

  @spec pick(atom(), tier(), keyword()) ::
          {:ok, String.t()} | {:error, :no_models_for_tier}
  def pick(vendor, tier, opts \\ [])
  def pick(_vendor, :escalation, _opts), do: {:error, :no_models_for_tier}

  def pick(vendor, tier, opts) do
    exclude = Keyword.get(opts, :exclude, [])

    weights =
      vendor
      |> tier_weights(tier, Keyword.get(opts, :profile))
      |> reweigh(Keyword.get(opts, :weights))

    case for({m, w} = mw <- weights, m not in exclude, w > 0, do: mw) do
      [] ->
        {:error, :no_models_for_tier}

      weighted ->
        rand_fn = Keyword.get(opts, :rand_fn, &:rand.uniform/1)
        total = weighted |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        {:ok, weighted_at(weighted, rand_fn.(total))}
    end
  end

  defp reweigh(tier_weights, %{} = given) do
    for {model, _} <- tier_weights do
      case Map.get(given, model) do
        w when is_integer(w) and w > 0 -> {model, w}
        _ -> {model, 0}
      end
    end
  end

  defp reweigh(tier_weights, _), do: tier_weights

  defp weighted_at([{model, _weight}], _roll), do: model

  defp weighted_at([{model, weight} | rest], roll) do
    if roll <= weight, do: model, else: weighted_at(rest, roll - weight)
  end

  @spec escalation_entries(atom() | nil) :: [entry()]
  def escalation_entries(vendor \\ nil) do
    all()
    |> Enum.filter(fn e ->
      :escalation in e.tiers and e.status in [:greenlit, :catalog] and
        (vendor == nil or e.vendor == vendor)
    end)
    |> Enum.sort_by(& &1.model)
  end

  @spec pick_escalated(atom(), keyword()) :: {:ok, String.t()} | {:error, :no_models_for_tier}
  def pick_escalated(vendor, opts \\ []) do
    weights = base_weights(vendor, :escalation)

    exclude =
      Keyword.get(opts, :exclude, []) ++
        fallback_exclusions(vendor, Keyword.get(opts, :unavailable, []))

    case for(
           %Entry{model: m} <- escalation_entries(vendor),
           m not in exclude,
           w = Map.get(weights, m, 1),
           w > 0,
           do: {m, w}
         ) do
      [] ->
        {:error, :no_models_for_tier}

      weighted ->
        rand_fn = Keyword.get(opts, :rand_fn, &:rand.uniform/1)
        total = weighted |> Enum.map(&elem(&1, 1)) |> Enum.sum()
        {:ok, weighted_at(weighted, rand_fn.(total))}
    end
  end

  @spec structured_output_modes(atom(), String.t() | nil) :: [atom()]
  def structured_output_modes(vendor, model) when is_binary(model) do
    case fetch(vendor, model) do
      {:ok, %Entry{structured_output: modes}} when is_list(modes) -> modes
      _ -> []
    end
  end

  def structured_output_modes(_vendor, _model), do: []

  @spec wire_max_tokens(atom(), String.t() | nil, pos_integer()) :: pos_integer()
  def wire_max_tokens(vendor, model, requested) when is_binary(model) and is_integer(requested) do
    requested + reasoning_allowance(vendor, model)
  end

  def wire_max_tokens(_vendor, _model, requested), do: requested

  @spec wire_max_tokens(atom(), String.t() | nil, pos_integer(), String.t() | nil) ::
          pos_integer()
  def wire_max_tokens(vendor, model, requested, effort) when effort in [nil, "none"],
    do: wire_max_tokens(vendor, model, requested)

  def wire_max_tokens(vendor, model, requested, _effort)
      when is_binary(model) and is_integer(requested) do
    allowance =
      case fetch(vendor, model) do
        {:ok, %Entry{reasoning_allowance: n}} when is_integer(n) and n > 0 -> n
        _ -> reasoning_class_allowance()
      end

    requested + allowance
  end

  def wire_max_tokens(_vendor, _model, requested, _effort), do: requested
  @reasoning_effort_values ~w(none minimal low medium high xhigh max)

  @spec reasoning_effort_values() :: [String.t()]
  def reasoning_effort_values, do: @reasoning_effort_values

  @spec normalize_reasoning_effort(term()) ::
          {:ok, String.t() | nil} | {:error, :invalid_reasoning_effort}
  def normalize_reasoning_effort(nil), do: {:ok, nil}

  def normalize_reasoning_effort(effort) when is_atom(effort),
    do: normalize_reasoning_effort(Atom.to_string(effort))

  def normalize_reasoning_effort(effort) when is_binary(effort) do
    if effort in @reasoning_effort_values,
      do: {:ok, effort},
      else: {:error, :invalid_reasoning_effort}
  end

  def normalize_reasoning_effort(_), do: {:error, :invalid_reasoning_effort}

  @spec reasoning_efforts(atom(), String.t() | nil) :: [String.t()] | :unprobed
  def reasoning_efforts(vendor, model) when is_binary(model) do
    case fetch(vendor, model) do
      {:ok, %Entry{reasoning_efforts: list}} when is_list(list) -> list
      _ -> :unprobed
    end
  end

  def reasoning_efforts(_vendor, _model), do: :unprobed

  @spec fit_reasoning_effort(atom(), String.t() | nil, String.t() | nil) :: String.t() | nil
  def fit_reasoning_effort(_vendor, _model, nil), do: nil

  def fit_reasoning_effort(vendor, model, asked) when is_binary(asked) do
    case reasoning_efforts(vendor, model) do
      :unprobed -> asked
      list -> if asked in list, do: asked, else: nil
    end
  end

  @reasoning_class_allowance 8_192

  @spec reasoning_allowance(atom(), String.t() | nil) :: non_neg_integer()
  def reasoning_allowance(vendor, model) when is_binary(model) do
    case fetch(vendor, model) do
      {:ok, entry} -> entry_allowance(entry)
      _ -> 0
    end
  end

  def reasoning_allowance(_vendor, _model), do: 0

  @spec reasoning_class_allowance() :: pos_integer()
  def reasoning_class_allowance, do: @reasoning_class_allowance

  defp entry_allowance(%Entry{reasoning_allowance: n}) when is_integer(n) and n > 0, do: n
  defp entry_allowance(%Entry{reasoning: false}), do: 0
  defp entry_allowance(%Entry{}), do: @reasoning_class_allowance

  @spec coding_unsuited() :: [String.t()]
  def coding_unsuited do
    for %Entry{model: m, task_fit: fit} <- escalation_entries(),
        is_list(fit),
        Enum.any?(fit, &(Map.get(&1, :class) == :coding and Map.get(&1, :fit) == :unsuited)),
        uniq: true,
        do: m
  end

  @spec fallback_exclusions(atom(), [String.t()]) :: [String.t()]
  def fallback_exclusions(vendor, unavailable) when is_list(unavailable) do
    fallbacks =
      for %Entry{model: m, fallback_for: p} <- escalation_entries(vendor),
          is_binary(p),
          do: {m, p}

    idle = for {m, p} <- fallbacks, p not in unavailable or m in unavailable, do: m
    replaced = for {_m, p} <- fallbacks, p in unavailable, do: p
    Enum.uniq(idle ++ replaced)
  end

  @spec fallback_for(atom(), String.t()) :: String.t() | nil
  def fallback_for(vendor, model) do
    case fetch(vendor, model) do
      {:ok, %Entry{fallback_for: p}} when is_binary(p) -> p
      _ -> nil
    end
  end

  @spec task_fit(atom(), String.t()) :: [map()]
  def task_fit(vendor, model) do
    case fetch(vendor, model) do
      {:ok, %Entry{task_fit: fit}} when is_list(fit) -> fit
      _ -> []
    end
  end

  defp config, do: Application.get_env(:crane, __MODULE__, [])
end
