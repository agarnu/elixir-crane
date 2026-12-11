# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions do
  @moduledoc """
  Decides which tools a given channel may use. It resolves a tool name to its manifest,
  classifies the manifest's reach into a tier, and makes static allow or deny decisions for a
  channel profile using holds, switches, omits, grants, a tier ceiling, and excluded reach
  classes. Unknown or unclassified tools are denied, and channels that are not characterized
  caller identities get zero trust. It also derives the lists of tools a channel can see,
  builds the lock records that gate a specific call, and can explain any single decision.
  - tier/1 and tier_of/1 map a tool's reach to :open, :append, :trusted, :locked, or
    :unclassified.
  - static_decision/2 returns {:allow | :deny, reason} for a tool under a channel profile.
  - allowed_tools/1 and catalog_tools/1 list the tools a channel may use or see.
  - locks_for/3 builds lock records for explicit manifest locks, holds, and whole-tool
    denials.
  - explain/2 reports a tool's tier, reach, hold status, static decision, and locks.
  """

  alias Crane.ExpertiseDirectoryServer
  alias Crane.Permissions.{ChannelPolicy, Reach}
  alias Crane.Tool.{Lock, Manifest}

  @type tier :: :open | :append | :trusted | :locked | :unclassified

  @spec manifest_for(String.t()) :: {:ok, Manifest.t()} | :unclassified | :unknown_tool
  def manifest_for(tool) when is_binary(tool) do
    case safe_resolve(tool) do
      nil ->
        :unknown_tool

      module ->
        case Manifest.of(module) do
          %Manifest{} = m -> {:ok, m}
          nil -> :unclassified
        end
    end
  end

  @spec tier(String.t()) :: tier()
  def tier(tool) when is_binary(tool) do
    case manifest_for(tool) do
      {:ok, %Manifest{reach: reach}} -> Reach.tier(reach)
      _ -> :unclassified
    end
  end

  @spec tier_of(Manifest.t() | nil) :: tier()
  def tier_of(%Manifest{reach: reach}), do: Reach.tier(reach)
  def tier_of(nil), do: :unclassified

  @spec static_allowed?(String.t() | nil, String.t()) :: boolean()
  def static_allowed?(channel, tool) when is_binary(tool) do
    case ChannelPolicy.profile(channel) do
      nil -> true
      profile -> match?({:allow, _}, static_decision(profile, tool))
    end
  end

  defp switched_off(tool) do
    case manifest_for(tool) do
      {:ok, %Manifest{reach: reach}} ->
        case Crane.Permissions.Switches.blocking(reach, nil, tool: tool) do
          {switch, _class} -> switch
          nil -> nil
        end

      _ ->
        nil
    end
  end

  @spec channel_denied?(String.t() | nil, String.t()) :: boolean()
  def channel_denied?(channel, tool), do: not static_allowed?(channel, tool)

  @spec static_decision(ChannelPolicy.profile(), String.t()) :: {:allow | :deny, term()}
  def static_decision(profile, tool) when is_map(profile) and is_binary(tool) do
    holds = ChannelPolicy.holds()

    cond do
      ChannelPolicy.zero_trust?(profile) ->
        {:deny, :uncharacterized_channel}

      Map.has_key?(holds, tool) ->
        {:deny, {:held, Map.fetch!(holds, tool)}}

      switched_off(tool) != nil ->
        {:deny, {:switched_off, switched_off(tool)}}

      Map.has_key?(profile.omits, tool) ->
        {:deny, {:omitted, Map.fetch!(profile.omits, tool)}}

      excluded_class(profile, tool) != nil ->
        {:deny, {:excluded_reach, excluded_class(profile, tool)}}

      Map.has_key?(profile.grants, tool) ->
        {:allow, {:granted, Map.fetch!(profile.grants, tool)}}

      true ->
        case manifest_for(tool) do
          {:ok, %Manifest{reach: reach}} ->
            tier = Reach.tier(reach)

            cond do
              not Reach.within?(tier, profile.ceiling) -> {:deny, {:tier, tier}}
              not Reach.auto_grant?(reach) -> {:deny, {:not_auto_granted, tier}}
              true -> {:allow, {:tier, tier}}
            end

          :unclassified ->
            {:deny, :unclassified}

          :unknown_tool ->
            {:deny, :unknown_tool}
        end
    end
  end

  @spec allowed_tools(String.t() | nil) :: {:ok, [String.t()]} | :ungated
  def allowed_tools(channel) do
    case ChannelPolicy.profile(channel) do
      nil ->
        :ungated

      profile ->
        derived =
          registered_tools()
          |> Enum.filter(&match?({:allow, _}, static_decision(profile, &1)))

        granted =
          profile.grants
          |> Map.keys()
          |> Enum.reject(
            &(Map.has_key?(profile.omits, &1) or ChannelPolicy.held?(&1) or
                excluded_class(profile, &1) != nil)
          )

        {:ok, (derived ++ granted) |> Enum.uniq() |> Enum.sort()}
    end
  end

  @spec catalog_tools(String.t() | nil) :: {:ok, [String.t()]} | :ungated
  def catalog_tools(channel) do
    case allowed_tools(channel) do
      {:ok, tools} ->
        unlisted = ChannelPolicy.catalog_omits(channel)

        {:ok,
         Enum.reject(tools ++ privilege_listed(channel), &Map.has_key?(unlisted, &1))
         |> Enum.uniq()
         |> Enum.sort()}

      :ungated ->
        :ungated
    end
  end

  @spec privilege_listed(String.t() | nil) :: [String.t()]
  def privilege_listed(channel) when is_binary(channel) do
    case ChannelPolicy.profile(channel) do
      nil ->
        []

      profile ->
        Crane.Mandate.PrivilegeRegistry.list(status: :active)
        |> Enum.filter(fn p ->
          Crane.Mandate.Privilege.wildcard?(p) and p.instance == %{} and is_list(p.channels) and
            channel in p.channels and
            match?(%{type: :seed}, p.source) and
            match?({:deny, {:tier, _}}, static_decision(profile, p.action))
        end)
        |> Enum.map(& &1.action)
        |> Enum.uniq()
    end
  rescue
    e ->
      Crane.FailSoft.record("permissions.privilege_listed", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("permissions.privilege_listed", {:exit, reason})
      []
  end

  def privilege_listed(_), do: []

  @spec gated_channels() :: [String.t()]
  def gated_channels, do: ChannelPolicy.gated_channels()

  @spec locks_for(String.t() | nil, String.t(), map()) :: [map()]
  def locks_for(channel, tool, params) when is_binary(tool) and is_map(params) do
    manifest =
      case manifest_for(tool) do
        {:ok, m} -> m
        :unclassified -> %Manifest{}
        :unknown_tool -> nil
      end

    if is_nil(manifest) do
      []
    else
      explicit =
        manifest
        |> Manifest.matching_locks(params)
        |> Enum.map(&%{kind: :explicit, lock: &1, instance: Lock.instance(&1, params)})

      gated? = not is_nil(ChannelPolicy.profile(channel))

      hold =
        case (gated? && Map.fetch(ChannelPolicy.holds(), tool)) || :error do
          {:ok, reason} ->
            lock = Lock.new(when: %{}, reach: [], key: manifest.key, note: "held: " <> reason)
            [%{kind: :hold, lock: lock, instance: Lock.instance(lock, params)}]

          :error ->
            []
        end

      whole =
        case ChannelPolicy.profile(channel) do
          nil ->
            if Reach.tier(manifest.reach) == :locked do
              lock =
                Lock.new(
                  when: %{},
                  reach: manifest.reach,
                  key: manifest.key,
                  note: "locked-tier tool used from an internal caller"
                )

              [%{kind: :whole_tool, lock: lock, instance: Lock.instance(lock, params)}]
            else
              []
            end

          profile ->
            case static_decision(profile, tool) do
              {:allow, _} ->
                []

              {:deny, {:held, _}} ->
                []

              {:deny, :uncharacterized_channel} ->
                lock =
                  Lock.new(
                    when: %{},
                    reach: manifest.reach,
                    key: manifest.key,
                    note:
                      "channel #{inspect(channel)} is not a characterized caller identity: zero trust"
                  )

                [%{kind: :whole_tool, lock: lock, instance: Lock.instance(lock, params)}]

              {:deny, reason} ->
                lock =
                  Lock.new(
                    when: %{},
                    reach: manifest.reach,
                    key: manifest.key,
                    note: "not statically permitted on #{channel}: #{inspect(reason)}"
                  )

                [%{kind: :whole_tool, lock: lock, instance: Lock.instance(lock, params)}]
            end
        end

      explicit ++ hold ++ whole
    end
  end

  @spec explain(String.t() | nil, String.t()) :: map()
  def explain(channel, tool) when is_binary(tool) do
    {reach, locks, tier} =
      case manifest_for(tool) do
        {:ok, %Manifest{} = m} -> {m.reach, m.locks, Reach.tier(m.reach)}
        _ -> {[], [], :unclassified}
      end

    static =
      case ChannelPolicy.profile(channel) do
        nil -> {:allow, :ungated}
        profile -> static_decision(profile, tool)
      end

    %{
      tool: tool,
      channel: channel,
      tier: tier,
      reach: reach,
      held: ChannelPolicy.held?(tool),
      static: static,
      locks:
        Enum.map(locks, fn %Lock{} = l ->
          %{when: l.when, reach: l.reach, tier: Reach.tier(l.reach), note: l.note}
        end)
    }
  end

  @spec registered_tools() :: [String.t()]
  def registered_tools do
    ExpertiseDirectoryServer.list_tools()
  rescue
    e ->
      Crane.FailSoft.record("permissions.registered_tools", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("permissions.registered_tools", {:exit, reason})
      []
  end

  defp excluded_class(profile, tool) do
    case ChannelPolicy.excludes_reach(profile) do
      [] ->
        nil

      _ ->
        case manifest_for(tool) do
          {:ok, %Manifest{reach: reach}} -> ChannelPolicy.excluded_class(profile, reach)
          _ -> nil
        end
    end
  end

  defp safe_resolve(tool) do
    ExpertiseDirectoryServer.resolve_tool_module(tool)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
