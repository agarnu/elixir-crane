# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.Availability do
  @moduledoc """
  Answers which vendor models are currently usable for a given profile. It combines models
  withdrawn by the vendor model registry with models marked degraded by the health gate, and
  uses that set to reorder model lists and to choose a default or substitute.
  - prefer/3 moves unavailable models to the end of a list and keeps the original order within
    each group.
  - configured/4 returns the default model, or the first usable substitute along with the
    reason the default was unavailable.
  - unavailable/2 returns a map from model name to :withdrawn or :degraded. Withdrawn entries
    take precedence over degraded ones.
  - The :withdrawn and :degraded options replace the registry and health lookups.
  - Errors from the health gate are recorded through FailSoft and treated as no degraded
    models.
  """

  alias Crane.Tools.VendorModel
  alias Crane.Vendor.HealthGate

  @type reason :: :withdrawn | :degraded

  @spec prefer(atom(), [String.t()], keyword()) :: [String.t()]
  def prefer(profile_id, models, opts \\ []) when is_list(models) do
    unavailable = unavailable(profile_id, opts)
    {ok, demoted} = Enum.split_with(models, &(not Map.has_key?(unavailable, &1)))
    ok ++ demoted
  end

  @spec configured(atom(), String.t(), [String.t()], keyword()) :: {String.t(), reason() | nil}
  def configured(profile_id, default, substitutes, opts \\ []) when is_binary(default) do
    unavailable = unavailable(profile_id, opts)

    case Map.get(unavailable, default) do
      nil ->
        {default, nil}

      reason ->
        case Enum.find(substitutes, &(&1 != default and not Map.has_key?(unavailable, &1))) do
          nil -> {default, nil}
          sub -> {sub, reason}
        end
    end
  end

  @spec unavailable(atom(), keyword()) :: %{String.t() => reason()}
  def unavailable(profile_id, opts \\ []) do
    withdrawn =
      Keyword.get_lazy(opts, :withdrawn, fn -> VendorModel.withdrawn_models(profile_id) end)

    degraded = Keyword.get_lazy(opts, :degraded, fn -> degraded(profile_id) end)

    Map.merge(Map.new(degraded, &{&1, :degraded}), Map.new(withdrawn, &{&1, :withdrawn}))
  end

  defp degraded(profile_id) do
    for {{^profile_id, model}, %{status: :degraded}} <- HealthGate.status(), do: model
  rescue
    e ->
      Crane.FailSoft.record("availability.degraded", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("availability.degraded", {:exit, reason})
      []
  end
end
