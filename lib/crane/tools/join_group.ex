# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.JoinGroup do
  @moduledoc """
  This tool lets an actor join a group. It checks that the groups layer is enabled, then
  resolves the acting actor from the job's context metadata, since identity is never taken
  from parameters. It then asks GroupsServer to add that actor and reports the resulting
  roster and leader. Unknown groups, groups that are no longer live, and actors at the
  per-actor group cap each produce a specific error. The tool performs no approval step,
  because joining is unilateral in the code.
  - execute/1 joins the named group as the actor from the job context.
  - describe/0 returns the tool's name, capabilities, and parameter schema.
  - A self-reported "actor" parameter is ignored and noted in the result.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance])
  end

  alias Crane.ContextBuffer
  alias Crane.Groups
  alias Crane.GroupsServer

  @impl true
  def describe do
    %{
      name: "join_group",
      capabilities: ["join-group", "group-membership"],
      description:
        "Join a group (see the groups section of governance_board for what " <>
          "exists). Joining is unilateral — nobody approves it — and you can " <>
          "leave at any time, just as unilaterally. Membership means you are " <>
          "part of that group's roster for its votes, and that the group's " <>
          "elected leader (if it has one) may address work to you; you can " <>
          "always decline that work. Your identity is taken from your job context.",
      params: [
        %{
          name: "group",
          type: "string",
          required: true,
          description: "the group id to join",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"group" => id} = params) when is_binary(id) and id != "" do
    with :ok <- enabled(),
         {:ok, actor} <- acting_actor(params) do
      case GroupsServer.join(GroupsServer, id, actor) do
        :ok ->
          group = GroupsServer.get(GroupsServer, id)

          {:ok,
           flag_ignored_actor(
             %{
               joined: true,
               group: id,
               actor: actor,
               members: (group && group.members) || [actor],
               leader: GroupsServer.leader_of(GroupsServer, id)
             },
             params
           )}

        {:error, {:unknown_group, _}} ->
          {:error, "no group '#{id}' — check the groups section of governance_board"}

        {:error, {:group_not_live, status}} ->
          {:error, "group '#{id}' is #{status} — it can no longer be joined"}

        {:error, {:actor_group_cap, cap}} ->
          {:error,
           "you are already in #{cap} live groups (the per-actor cap) — leave " <>
             "one before joining another"}

        {:error, reason} ->
          {:error, "could not join '#{id}': #{inspect(reason)}"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "requires 'group' (string): the group id to join"}

  defp enabled do
    if Groups.enabled?() do
      :ok
    else
      {:error,
       "the groups layer is disabled on this system (:groups_enabled) — " <>
         "coordinate through the address board, planes, or council topics instead"}
    end
  end

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "group membership requires attributable identity"}
    end
  end

  defp acting_actor(_),
    do: {:error, :unattributable, "missing '__job_id__' (injected by ToolRunner)"}

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp flag_ignored_actor(result, %{"actor" => _}),
    do:
      Map.put(
        result,
        :note,
        "self-reported 'actor' param ignored; identity comes from job context"
      )

  defp flag_ignored_actor(result, _params), do: result
end
