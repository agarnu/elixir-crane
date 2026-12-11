# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ToolBonding do
  @moduledoc """
  Derives the bonding pairs that link a tool call to the actor that made it and to the other
  tools used in the same job, and records those pairs in the expertise directory after a
  successful call. A tool name is resolved to a registered actor id, trying the hyphenated
  form of an underscored name first. Always-visible tools are excluded, and channel actors do
  not bond with the tools they call. Recording is skipped when the job's provenance does not
  count toward experience.
  - pairs/4 returns the deduplicated actor-tool and other-tool-tool pairs for a tool call.
  - after_call/4 records interactions for successful calls and returns the updated tools_used
    list.
  - tool_actor/2 resolves a tool name to a registered actor id.
  - bonds?/1 reports whether a job's provenance counts toward experience.
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS

  @type pair :: {String.t(), String.t()}

  @spec pairs(String.t(), [String.t()], String.t() | nil, (String.t() -> map() | nil)) :: [pair()]
  def pairs(tool_name, tools_used, actor_id, lookup \\ &EDS.get_soul/1)

  def pairs(tool_name, tools_used, actor_id, lookup)
      when is_binary(tool_name) and is_list(tools_used) do
    with false <- tool_name in tools_used,
         false <- tool_name in EDS.always_visible(),
         {:ok, tool} <- tool_actor(tool_name, lookup) do
      tool_pairs =
        tools_used
        |> Enum.reject(&(&1 in EDS.always_visible()))
        |> Enum.map(&tool_actor(&1, lookup))
        |> Enum.flat_map(fn
          {:ok, other} when other != tool -> [{other, tool}]
          _ -> []
        end)

      actor_pairs =
        if actor_bonds?(actor_id, tool, lookup), do: [{actor_id, tool}], else: []

      Enum.uniq(actor_pairs ++ tool_pairs)
    else
      _ -> []
    end
  end

  def pairs(_tool_name, _tools_used, _actor_id, _lookup), do: []

  @spec after_call(map(), String.t(), map(), String.t() | nil) :: [String.t()]
  def after_call(payload, tool_name, observation, job_id \\ nil)

  def after_call(payload, tool_name, observation, job_id)
      when is_map(payload) and is_map(observation) do
    tools_used = Map.get(payload, :tools_used, []) || []

    if Map.get(observation, :ok) == true and is_binary(tool_name) do
      try do
        if bonds?(job_id) do
          actor_id = Map.get(payload, :actor_id)

          tool_name
          |> pairs(tools_used, actor_id)
          |> Enum.each(fn {a, b} -> EDS.record_interaction(a, b) end)
        end
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end

      if tool_name in tools_used, do: tools_used, else: tools_used ++ [tool_name]
    else
      tools_used
    end
  end

  def after_call(payload, _tool_name, _observation, _job_id) when is_map(payload),
    do: Map.get(payload, :tools_used, []) || []

  @spec bonds?(String.t() | nil) :: boolean()
  def bonds?(job_id) when is_binary(job_id),
    do: Crane.Context.Provenance.counts?(Crane.Context.Provenance.scope(job_id), :experience)

  def bonds?(_), do: true

  @spec tool_actor(String.t(), (String.t() -> map() | nil)) :: {:ok, String.t()} | :error
  def tool_actor(tool_name, lookup \\ &EDS.get_soul/1)

  def tool_actor(tool_name, lookup) when is_binary(tool_name) and tool_name != "" do
    hyphenated = String.replace(tool_name, "_", "-")

    cond do
      registered?(hyphenated, lookup) -> {:ok, hyphenated}
      hyphenated != tool_name and registered?(tool_name, lookup) -> {:ok, tool_name}
      true -> :error
    end
  end

  def tool_actor(_, _), do: :error

  defp actor_bonds?(actor_id, tool, lookup) when is_binary(actor_id) and actor_id != "" do
    actor_id != tool and
      case lookup.(actor_id) do
        nil -> false
        soul -> field(soul, :type) != "channel"
      end
  end

  defp actor_bonds?(_, _, _), do: false

  defp registered?(id, lookup), do: not is_nil(lookup.(id))

  defp field(soul, key), do: Map.get(soul, key) || Map.get(soul, to_string(key))
end
