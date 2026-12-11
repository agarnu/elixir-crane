# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.LeaveGroup do
  @moduledoc """
  Tool that lets an actor leave a group it belongs to. Leaving is immediate and needs no
  approval or reason. The acting actor is taken from the job context, not from parameters, and
  any self-reported 'actor' value is ignored and flagged in the result. The tool refuses when
  the groups layer is disabled or the job has no attributable actor. Leaving does not release
  work the actor has already claimed.
  - execute/1 takes a 'group' id and returns left, group, actor, and vacated_leadership fields
  - describe/0 declares the tool name, capabilities, and its single required parameter
  - manifest/0 declares the governance reach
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
      name: "leave_group",
      capabilities: ["leave-group", "group-membership"],
      description:
        "Leave a group you belong to. Unilateral and immediate — nobody " <>
          "approves it, and no reason is required. After leaving you are no " <>
          "longer on that group's roster for its votes, and its elected leader " <>
          "can no longer address work to you. If you are the leader, leaving " <>
          "also gives up the mandate. Work you already claimed stays yours. " <>
          "Your identity is taken from your job context.",
      params: [
        %{
          name: "group",
          type: "string",
          required: true,
          description: "the group id to leave",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"group" => id} = params) when is_binary(id) and id != "" do
    with :ok <- enabled(),
         {:ok, actor} <- acting_actor(params) do
      was_leader? = GroupsServer.leader_of(GroupsServer, id) == actor

      case GroupsServer.leave(GroupsServer, id, actor) do
        :ok ->
          {:ok,
           flag_ignored_actor(
             %{
               left: true,
               group: id,
               actor: actor,
               vacated_leadership: was_leader?
             },
             params
           )}

        {:error, {:unknown_group, _}} ->
          {:error, "no group '#{id}' — check the groups section of governance_board"}

        {:error, {:group_not_live, status}} ->
          {:error, "group '#{id}' is #{status} — there is nothing left to leave"}

        {:error, {:not_a_member, _}} ->
          {:error, "you are not a member of '#{id}'"}

        {:error, reason} ->
          {:error, "could not leave '#{id}': #{inspect(reason)}"}
      end
    end
  end

  def execute(_), do: {:error, :schema, "requires 'group' (string): the group id to leave"}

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
