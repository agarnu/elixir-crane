# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Workgroup do
  @moduledoc """
  Decides whether a workgroup has enough agentic members to act as a governance body. It
  counts the group's members that satisfy an agentic predicate and compares that count against
  a configurable minimum. The check can be turned off per call or through application
  configuration. A failing check returns a structured error with the group's member counts and
  a hint for the caller. The module only reports on membership and does not change it.
  - min_agentic/0: the configured minimum, defaulting to 3.
  - agentic_members/2: filters a group's members using the :agentic? option, which defaults to
    RosterEscalation.judging?/1.
  - constituted?/2: returns true when the agentic count meets the minimum.
  - check_constituted/2: returns :ok or {:error, {:workgroup_not_constituted, details}}, and
    returns :ok without checking when mode is :off.
  - mode/1: returns :enforce or :off, read from the :workgroup_floor option or the
    :workgroup_floor_mode config key.
  """

  @default_min_agentic 3

  @spec min_agentic() :: pos_integer()
  def min_agentic, do: Application.get_env(:crane, :workgroup_min_agentic, @default_min_agentic)

  @spec agentic_members(map(), keyword()) :: [String.t()]
  def agentic_members(%{members: members}, opts \\ []) when is_list(members) do
    agentic? = Keyword.get(opts, :agentic?, &Crane.Governance.RosterEscalation.judging?/1)
    Enum.filter(members, agentic?)
  end

  @spec constituted?(map(), keyword()) :: boolean()
  def constituted?(group, opts \\ []), do: length(agentic_members(group, opts)) >= min_agentic()

  @spec check_constituted(map(), keyword()) :: :ok | {:error, {:workgroup_not_constituted, map()}}
  def check_constituted(group, opts \\ []) do
    if mode(opts) == :off, do: :ok, else: do_check(group, opts)
  end

  @spec mode(keyword()) :: :enforce | :off
  def mode(opts \\ []) do
    case Keyword.get(
           opts,
           :workgroup_floor,
           Application.get_env(:crane, :workgroup_floor_mode, :enforce)
         ) do
      :off -> :off
      _ -> :enforce
    end
  end

  defp do_check(group, opts) do
    agentic = agentic_members(group, opts)
    floor = min_agentic()

    if length(agentic) >= floor do
      :ok
    else
      {:error,
       {:workgroup_not_constituted,
        %{
          group: Map.get(group, :id),
          agentic: length(agentic),
          required: floor,
          members: length(Map.get(group, :members, [])),
          hint:
            "a workgroup needs at least #{floor} agentic members before it can act as a governance body; " <>
              "it has #{length(agentic)} — call for members, or put the question to the scope's participants"
        }}}
    end
  end
end
