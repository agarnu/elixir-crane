# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Actuator do
  @moduledoc """
  Checks the parameters submitted to an actuator, a privilege whose bounds limit what may be
  passed, and validates actuator and standing grants. Review returns ok or a list of findings
  for parameters outside the declared envelope, and rework_message/2 renders those findings as
  text. An actuator grant is rejected unless its bounds are well formed, it does not exclude
  its own action, and its action's manifest reach contains none of the capabilities listed in
  authoring_reach/0. excluded?/2 reports whether an active actuator grant held by the caller
  excludes a given action.
  - review/2 checks a parameter map against an actuator's bounds.
  - review_declared/2 checks only the parameters the bounds declare.
  - validate_grant/1 checks the shape of actuator and standing grants.
  - excluded?/2 finds an active actuator grant that excludes an action.
  - authoring_reach/0 lists the capabilities an actuator's action may not reach.
  """

  alias Crane.Mandate.Privilege
  alias Crane.Permissions
  alias Crane.Tool.Manifest

  @type finding :: %{param: String.t(), value: term(), requirement: String.t()}
  @type bound ::
          {:between, number(), number()}
          | {:one_of, [term()]}
          | {:max_length, pos_integer()}
          | :passthrough
          | {:forbidden, String.t()}
  @authoring_reach [
    :plan_mutation,
    :soul_mutation,
    :skill_mutation,
    :actor_spawn,
    :governance,
    :code_exec,
    :filesystem_write
  ]

  @spec authoring_reach() :: [atom()]
  def authoring_reach, do: @authoring_reach

  @spec review(Privilege.t(), map()) :: :ok | {:rework, [finding()]} | {:error, :not_an_actuator}
  def review(%Privilege{kind: :actuator, bounds: bounds}, params) when is_map(params) do
    review_bounds(bounds || %{}, params)
  end

  def review(%Privilege{}, _params), do: {:error, :not_an_actuator}

  @spec review_bounds(map(), map()) :: :ok | {:rework, [finding()]}
  def review_bounds(bounds, params) when is_map(bounds) and is_map(params) do
    params
    |> Enum.sort_by(fn {k, _} -> to_string(k) end)
    |> Enum.flat_map(fn {key, value} -> check_param(bounds, to_string(key), value) end)
    |> case do
      [] -> :ok
      findings -> {:rework, findings}
    end
  end

  @spec review_declared(map(), map()) :: :ok | {:rework, [finding()]}
  def review_declared(bounds, params) when is_map(bounds) and is_map(params) do
    params
    |> Map.take(Map.keys(bounds))
    |> then(&review_bounds(bounds, &1))
  end

  defp check_param(bounds, key, value) do
    case Map.fetch(bounds, key) do
      :error ->
        [
          %{
            param: key,
            value: value,
            requirement:
              "not in this actuator's declared envelope (accepted: " <>
                "#{bounds |> Map.keys() |> Enum.sort() |> inspect()})"
          }
        ]

      {:ok, bound} ->
        case check_bound(bound, value) do
          :ok -> []
          {:bad, requirement} -> [%{param: key, value: value, requirement: requirement}]
        end
    end
  end

  defp check_bound(:passthrough, _value), do: :ok

  defp check_bound({:forbidden, why}, _value),
    do: {:bad, "must not be supplied to this actuator: #{why}"}

  defp check_bound({:between, min, max}, value) when is_number(value) do
    if value >= min and value <= max, do: :ok, else: {:bad, "must be between #{min} and #{max}"}
  end

  defp check_bound({:between, min, max}, _value),
    do: {:bad, "must be a number between #{min} and #{max}"}

  defp check_bound({:one_of, allowed}, value) do
    if value in allowed, do: :ok, else: {:bad, "must be one of #{inspect(Enum.sort(allowed))}"}
  end

  defp check_bound({:max_length, n}, value) when is_binary(value) do
    if String.length(value) <= n, do: :ok, else: {:bad, "must be at most #{n} characters"}
  end

  defp check_bound({:max_length, n}, _value),
    do: {:bad, "must be a string of at most #{n} characters"}

  @spec rework_message(String.t(), [finding()]) :: String.t()
  def rework_message(role, findings) when is_binary(role) and is_list(findings) do
    items =
      findings
      |> Enum.map(fn f -> "'#{f.param}' = #{shown_value(f.value)} — #{f.requirement}" end)
      |> Enum.join("; ")

    "the #{role} actuator returns this submission for rework rather than reshaping it " <>
      "(it validates and launches; it does not decide parameters): #{items}."
  end

  @value_preview 120

  defp shown_value(value) when is_binary(value) do
    n = String.length(value)

    if n > @value_preview do
      "a #{n}-character string beginning #{inspect(String.slice(value, 0, @value_preview))}"
    else
      inspect(value)
    end
  end

  defp shown_value(value), do: inspect(value)

  @spec validate_grant(Privilege.t()) :: :ok | {:error, term()}
  def validate_grant(%Privilege{kind: :actuator} = p) do
    cond do
      not is_map(p.bounds) ->
        {:error, {:actuator_without_bounds, p.id}}

      p.action in p.excludes ->
        {:error, {:actuator_excludes_own_action, p.id, p.action}}

      true ->
        case Enum.reject(Map.values(p.bounds), &valid_bound?/1) do
          [] -> validate_action_reach(p)
          bad -> {:error, {:actuator_bad_bound, p.id, bad}}
        end
    end
  end

  def validate_grant(%Privilege{kind: :standing} = p) do
    cond do
      not is_nil(p.bounds) -> {:error, {:standing_with_bounds, p.id}}
      p.excludes != [] -> {:error, {:standing_with_excludes, p.id}}
      true -> :ok
    end
  end

  def validate_grant(%Privilege{kind: kind, id: id}),
    do: {:error, {:bad_privilege_kind, id, kind}}

  defp valid_bound?(:passthrough), do: true
  defp valid_bound?({:forbidden, why}), do: is_binary(why)
  defp valid_bound?({:between, min, max}), do: is_number(min) and is_number(max) and min <= max
  defp valid_bound?({:one_of, allowed}), do: is_list(allowed) and allowed != []
  defp valid_bound?({:max_length, n}), do: is_integer(n) and n > 0
  defp valid_bound?(_), do: false

  defp validate_action_reach(%Privilege{action: action, id: id}) do
    case Permissions.manifest_for(action) do
      {:ok, %Manifest{reach: reach}} ->
        case Enum.filter(reach, &(&1 in @authoring_reach)) do
          [] -> :ok
          offending -> {:error, {:actuator_over_authoring_action, id, action, offending}}
        end

      :unclassified ->
        {:error, {:actuator_over_unclassified_action, id, action}}

      :unknown_tool ->
        :ok
    end
  end

  @spec excluded?([Privilege.t()], String.t()) :: {true, Privilege.t()} | false
  def excluded?(holder_grants, action) when is_list(holder_grants) and is_binary(action) do
    holder_grants
    |> Enum.filter(&(&1.kind == :actuator and Privilege.active?(&1)))
    |> Enum.find(&(action in &1.excludes))
    |> case do
      nil -> false
      p -> {true, p}
    end
  end
end
