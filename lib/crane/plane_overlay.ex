# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PlaneOverlay do
  @moduledoc """
  This module applies plane overlays to request parameters. It resolves the overlay for a
  plane identifier and clamps the clampable parameters (temperature, max_tokens,
  thinking_budget) so an overlay can only narrow a base value, never widen it. Requests that
  would widen a value, use a non-clampable key, or supply a non-numeric value are returned as
  violations and not applied. It also renders plane priors as a prompt block and reports
  whether the plane mode is observe or enforce.
  - effective/1 resolves the overlay for a plane id, returning an empty map when none exists
    or resolution fails.
  - params_for/2 clamps requested params to their base values and returns the params with any
    violations.
  - narrowing_violations/2 lists child overlay params that would widen a parent value.
  - prompt_block/1 renders overlay priors as a plane context section.
  - mode/0 and enforce?/0 read the :plane_mode application setting, defaulting to observe.
  """

  require Logger

  alias Crane.{Plane, PlaneResolver, Planes}
  @clampable ~w(temperature max_tokens thinking_budget)a

  @type violation :: %{
          param: atom(),
          base: number(),
          requested: number(),
          reason: :widening | :not_clampable | :not_a_number
        }

  @spec clampable_params() :: [atom()]
  def clampable_params, do: @clampable

  @spec effective(String.t() | nil) :: map()
  def effective(nil), do: %{}

  def effective(plane_id) when is_binary(plane_id) do
    case Planes.get(plane_id) do
      %Plane{} = plane -> PlaneResolver.effective_overlay(plane).overlay
      nil -> %{}
    end
  rescue
    e ->
      Crane.FailSoft.record("plane_overlay.effective", e)
      %{}
  end

  def effective(_other), do: %{}

  @spec params_for(map(), map()) :: {map(), [violation()]}
  def params_for(base_params, overlay) when is_map(base_params) and is_map(overlay) do
    case get_in(overlay, ["params", "*"]) do
      settings when is_map(settings) and map_size(settings) > 0 ->
        Enum.reduce(settings, {base_params, []}, fn {key, requested}, {params, violations} ->
          apply_param(params, violations, key, requested)
        end)

      _ ->
        {base_params, []}
    end
  rescue
    e ->
      Logger.warning(
        "[plane_overlay] params resolution failed, using base: #{Exception.message(e)}"
      )

      {base_params, []}
  end

  def params_for(base_params, _overlay), do: {base_params, []}

  defp apply_param(params, violations, key, requested) do
    case clampable_key(key) do
      nil ->
        {params,
         [%{param: key, base: nil, requested: requested, reason: :not_clampable} | violations]}

      param ->
        base = Map.get(params, param)
        clamp(params, violations, param, base, requested)
    end
  end

  defp clamp(params, violations, param, nil, requested) do
    {params,
     [%{param: param, base: nil, requested: requested, reason: :not_clampable} | violations]}
  end

  defp clamp(params, violations, param, base, requested)
       when is_number(base) and is_number(requested) do
    if requested <= base do
      {Map.put(params, param, requested), violations}
    else
      Logger.warning(
        "[plane_overlay] plane overlay would WIDEN #{param} (#{inspect(base)} -> " <>
          "#{inspect(requested)}) — clamping to base (narrowing-only invariant)"
      )

      {params,
       [%{param: param, base: base, requested: requested, reason: :widening} | violations]}
    end
  end

  defp clamp(params, violations, param, base, requested) do
    {params,
     [%{param: param, base: base, requested: requested, reason: :not_a_number} | violations]}
  end

  defp clampable_key(key) when is_atom(key), do: if(key in @clampable, do: key)
  defp clampable_key("temperature"), do: :temperature
  defp clampable_key("max_tokens"), do: :max_tokens
  defp clampable_key("thinking_budget"), do: :thinking_budget
  defp clampable_key(_other), do: nil

  @spec narrowing_violations(map(), map()) :: [violation()]
  def narrowing_violations(parent_overlay, child_delta)
      when is_map(parent_overlay) and is_map(child_delta) do
    parent_params = get_in(parent_overlay, ["params", "*"]) || %{}
    child_params = get_in(child_delta, ["params", "*"]) || %{}

    Enum.flat_map(child_params, fn {key, requested} ->
      with param when not is_nil(param) <- clampable_key(key),
           base when is_number(base) <- Map.get(parent_params, to_string(key)),
           true <- is_number(requested),
           true <- requested > base do
        [%{param: param, base: base, requested: requested, reason: :widening}]
      else
        _ -> []
      end
    end)
  end

  def narrowing_violations(_parent_overlay, _child_delta), do: []

  @spec prompt_block(map()) :: String.t()
  def prompt_block(overlay) when is_map(overlay) do
    case get_in(overlay, ["priors", "*"]) do
      priors when is_map(priors) and map_size(priors) > 0 ->
        lines =
          priors
          |> Enum.sort_by(fn {k, _v} -> to_string(k) end)
          |> Enum.map(fn {k, v} -> "- #{k}: #{render_value(v)}" end)
          |> Enum.join("\n")

        "## PLANE CONTEXT\nThis work runs under a plane regime that assumes:\n" <> lines

      _ ->
        ""
    end
  rescue
    e ->
      Crane.FailSoft.record("plane_overlay.prompt_block", e)
      ""
  end

  def prompt_block(_overlay), do: ""

  defp render_value(v) when is_binary(v), do: v
  defp render_value(v) when is_number(v) or is_atom(v), do: to_string(v)

  defp render_value(v) do
    case Jason.encode(v) do
      {:ok, json} -> json
      _ -> inspect(v)
    end
  end

  @spec mode() :: :observe | :enforce
  def mode do
    case Application.get_env(:crane, :plane_mode, :observe) do
      :enforce -> :enforce
      _ -> :observe
    end
  end

  @spec enforce?() :: boolean()
  def enforce?, do: mode() == :enforce
end
