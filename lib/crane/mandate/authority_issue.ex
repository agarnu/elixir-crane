# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.AuthorityIssue do
  @moduledoc """
  This module decides whether a credential may be issued directly for an action on a given
  instance. Requests from protected principals and actions classified as economic are allowed.
  Other actions are classified by strength and reach, and those needing operator signoff pass
  only under a standing carve-out checked through the privilege registry, with the requested
  TTL capped by configuration. Checks that raise are converted into an operator signoff error.
  The module also builds the refusal text returned to callers.
  - carve_out_action/0 returns the action name used for the carve-out.
  - max_carve_out_ttl/0 reads the TTL cap from the crane application environment.
  - check/5 classifies an issue request and returns a verdict.
  - refusal_message/2 renders a message for an error verdict.
  """

  alias Crane.Governance.Protected
  alias Crane.Mandate.{PrivilegeRegistry, Strength}

  @carve_out_action "mandate:authority_issue"
  @default_max_ttl 86_400

  @type verdict ::
          :ok
          | {:ok, {:standing, Crane.Mandate.Privilege.t()}}
          | {:error, {:operator_signoff_required, String.t()}}
          | {:error, {:carve_out_ttl, pos_integer(), pos_integer()}}

  @spec carve_out_action() :: String.t()
  def carve_out_action, do: @carve_out_action

  @spec max_carve_out_ttl() :: pos_integer()
  def max_carve_out_ttl,
    do: Application.get_env(:crane, :authority_issue_carve_out_max_ttl_seconds, @default_max_ttl)

  @spec check(String.t(), map(), String.t(), pos_integer() | nil, keyword()) :: verdict()
  def check(action, instance, issued_by, ttl_seconds \\ nil, opts \\ [])

  def check(action, instance, issued_by, ttl_seconds, opts)
      when is_binary(action) and is_map(instance) and is_binary(issued_by) do
    if Protected.principal?(issued_by) do
      :ok
    else
      strength = Strength.for_action(action, instance)

      if Strength.economic?(strength) do
        :ok
      else
        case Strength.operator_signoff(action, strength, Strength.reach_for(action, instance)) do
          :internal_process -> :ok
          {:required, why} -> carve_out(action, instance, issued_by, ttl_seconds, why, opts)
        end
      end
    end
  rescue
    e ->
      {:error,
       {:operator_signoff_required, "could not classify '#{action}': #{Exception.message(e)}"}}
  end

  def check(action, _instance, _issued_by, _ttl, _opts),
    do: {:error, {:operator_signoff_required, "malformed issue request for #{inspect(action)}"}}

  defp carve_out(action, instance, issued_by, ttl_seconds, why, opts) do
    params = instance |> stringify() |> Map.put("action", action)
    check_opts = [channel: nil] ++ Keyword.take(opts, [:table])

    case PrivilegeRegistry.check(@carve_out_action, params, issued_by, check_opts) do
      {:ok, p} ->
        max = max_carve_out_ttl()

        ttl = ttl_int(ttl_seconds)

        if is_integer(ttl) and ttl > max,
          do: {:error, {:carve_out_ttl, ttl, max}},
          else: {:ok, {:standing, p}}

      _ ->
        {:error, {:operator_signoff_required, why}}
    end
  end

  defp ttl_int(n) when is_integer(n), do: n
  defp ttl_int(n) when is_float(n), do: trunc(n)

  defp ttl_int(s) when is_binary(s) do
    case Integer.parse(s) do
      {n, _} -> n
      :error -> nil
    end
  end

  defp ttl_int(_), do: nil

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  @spec refusal_message(String.t(), term()) :: String.t()
  def refusal_message(action, {:operator_signoff_required, why}) do
    "'#{action}' is not issued directly by this credential: a petition for it would be decided by " <>
      "the operator (#{why}). Ask the operator instead with POST /governance/preapprovals, which " <>
      "reaches the operator's chat at once and lets a waiting job run as soon as the operator approves."
  end

  def refusal_message(action, {:carve_out_ttl, asked, max}) do
    "'#{action}' may be issued directly under its standing carve-out for at most #{max} s; " <>
      "#{asked} s was asked. Issue a shorter key, or petition for a longer one."
  end
end
