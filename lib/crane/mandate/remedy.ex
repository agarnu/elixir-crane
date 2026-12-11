# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Remedy do
  @moduledoc """
  Builds the guidance text that tells a reasoning loop how to obtain a mandate for a tool it
  cannot yet use. It finds the actors holding active standing privileges for that tool,
  leaving out wildcard and frame grants, the requesting principal, and actors whose soul is
  not active or idle with agency at least one. It also states whether a petition is decided
  within the same request or opens one for someone else to pass. Lookup failures are recorded
  fail-soft and degrade to an empty list or a conservative sentence.
  - performers_to_delegate/3 returns sorted, unique eligible holder ids for a tool and
    channel.
  - delegate_sentence/3 names the first eligible actor and suggests a delegate call, or
    returns an empty string.
  - petition_sentence/2 chooses same-request or petition wording from the stance decision made
    at open.
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.StanceDriver
  alias Crane.Mandate.PrivilegeRegistry

  @spec performers_to_delegate(String.t(), String.t() | nil, String.t() | nil | :any) :: [
          String.t()
        ]
  def performers_to_delegate(tool, principal \\ nil, channel \\ :any) when is_binary(tool) do
    PrivilegeRegistry.list(action: tool, status: :active)
    |> Enum.filter(
      &(&1.kind == :standing and not Crane.Mandate.Privilege.wildcard?(&1) and
          not Crane.Mandate.Privilege.frame_grant?(&1) and
          applies?(&1, channel))
    )
    |> Enum.map(& &1.holder)
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reject(&(&1 == principal))
    |> Enum.filter(&delegable?/1)
  rescue
    e ->
      Crane.FailSoft.record("remedy.performers_to_delegate", e)
      []
  catch
    kind, reason ->
      Crane.FailSoft.record("remedy.performers_to_delegate", {kind, reason})
      []
  end

  @spec petition_sentence(String.t(), String.t() | nil) :: String.t()
  def petition_sentence(tool, principal) when is_binary(tool) do
    if StanceDriver.decided_at_open?(tool, principal) do
      "Its stakeholders' sign-off is computed INSIDE that same request_mandate call. The " <>
        "call comes back PASSED, and the mandate is then already yours, so call '#{tool}' " <>
        "straight away with the same parameters. Or it comes back REJECTED, and each " <>
        "position says what to change. Nobody else has to act, so do not report it as " <>
        "waiting or unavailable before you have tried it."
    else
      "It opens a petition for someone else to pass; it does not permit anything by itself, " <>
        "and opening it again changes nothing."
    end
  rescue
    _ ->
      "It opens a petition for someone else to pass; it does not permit anything by itself, " <>
        "and opening it again changes nothing."
  end

  @spec delegate_sentence(String.t(), String.t() | nil, String.t() | nil | :any) :: String.t()
  def delegate_sentence(tool, principal, channel \\ :any) when is_binary(tool) do
    case performers_to_delegate(tool, principal, channel) do
      [] ->
        ""

      [actor | _] = actors ->
        "The go-to actor for '#{tool}' is #{Enum.map_join(actors, " or ", &"'#{&1}'")}. It holds " <>
          "standing permission to use it and needs no mandate. You can hand it the whole task " <>
          "with delegate(actor_id: '#{actor}', goal: <what the result must be>) instead of " <>
          "petitioning. "
    end
  end

  defp applies?(p, :any), do: is_nil(p.channels)
  defp applies?(p, channel), do: Crane.Mandate.Privilege.applies_on?(p, channel)

  defp delegable?(actor) do
    case EDS.get_soul(actor) do
      soul when is_map(soul) ->
        status = to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")
        agency = Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0
        status in ["active", "idle"] and is_integer(agency) and agency >= 1

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end
end
