# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Standing do
  @moduledoc """
  Decides whether an actor identity has attested standing to act through a channel. A
  principal counts as attested when the expertise directory holds a soul for it whose status
  is not one of the inactive statuses (shadow, spawning, ossified), and a missing status is
  treated as active. The channel's profile must declare the same actor through ChannelPolicy,
  and operator_admits? also requires a trust level from the operator list. Lookup errors and
  exits count as not attested.
  - attested?/1 returns a boolean for a principal
  - check/1 returns {:ok, principal} or a tagged error reason
  - admits?/2 and operator_admits?/2 check a channel profile against a principal
  - operator_trust?/1 and operator_trust/0 expose the trust levels treated as operator
  - describe/0 and describe/1 return a text summary of the rule
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Permissions.ChannelPolicy
  @inactive_statuses ~w(shadow spawning ossified)
  @operator_trust [:operator_verified, :operator]

  @spec attested?(term()) :: boolean()
  def attested?(principal) when is_binary(principal) and principal != "" do
    case EDS.get_soul(principal) do
      soul when is_map(soul) -> status(soul) not in @inactive_statuses
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def attested?(_), do: false

  @spec check(term()) :: {:ok, String.t()} | {:error, :no_principal | {:not_attested, atom()}}
  def check(principal) when is_binary(principal) and principal != "" do
    case safe_soul(principal) do
      soul when is_map(soul) ->
        if status(soul) in @inactive_statuses do
          {:error, {:not_attested, :inactive_actor}}
        else
          {:ok, principal}
        end

      _ ->
        {:error, {:not_attested, :unregistered_actor}}
    end
  end

  def check(_), do: {:error, :no_principal}

  @spec admits?(map() | nil, term()) :: boolean()
  def admits?(profile, principal) when is_map(profile) do
    case ChannelPolicy.channel_actor(profile) do
      nil -> false
      ^principal -> attested?(principal)
      _ -> false
    end
  end

  def admits?(_profile, _principal), do: false

  @spec operator_admits?(map() | nil, term()) :: boolean()
  def operator_admits?(profile, principal) when is_map(profile),
    do: operator_trust?(profile) and admits?(profile, principal)

  def operator_admits?(_profile, _principal), do: false

  @spec operator_trust?(map() | nil) :: boolean()
  def operator_trust?(%{} = profile),
    do: Map.get(profile, :trust) in @operator_trust

  def operator_trust?(_), do: false

  @spec operator_trust() :: [atom()]
  def operator_trust, do: @operator_trust

  @spec describe() :: String.t()
  def describe do
    "attested standing: the channel's own declared actor identity, registered in the expertise " <>
      "directory and not #{Enum.join(@inactive_statuses, "/")}"
  end

  @spec describe(map() | nil) :: String.t()
  def describe(profile) do
    case ChannelPolicy.channel_actor(profile) do
      nil ->
        describe() <> " — and this channel declares no such actor, so the route is closed here"

      id ->
        describe() <> " (on this channel: #{id})"
    end
  end

  @spec inactive_statuses() :: [String.t()]
  def inactive_statuses, do: @inactive_statuses

  defp safe_soul(principal) do
    EDS.get_soul(principal)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp status(soul), do: to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")
end
