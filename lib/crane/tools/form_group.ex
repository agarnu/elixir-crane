# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.FormGroup do
  @moduledoc """
  Implements the form_group tool, which creates a named coordination group and enrolls the
  calling actor as its first member. It validates the id, name, purpose, and plane scope, and
  rejects a multi-plane group unless cross_plane is set. The acting identity comes from the
  job context rather than from caller-supplied params, and the tool returns an error when the
  groups layer is disabled or the actor cannot be attributed. Storage and the group, actor,
  and size caps are delegated to the groups server, and its errors are returned as text.
  - execute/1 forms a group through GroupsServer and returns the roster with no leader
  - describe/0 gives the tool name, capabilities, and parameter schema
  - requested_planes/1 normalizes plane_id and planes into a deduplicated list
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
      name: "form_group",
      capabilities: ["form-group", "group-formation"],
      description:
        "Form a group: a lightweight, named coordination context — an office " <>
          "or a standing work meeting, not a plane. A group has a roster and " <>
          "optionally an elected leader, and nothing else: no capabilities, no " <>
          "resources, no authority over anyone who has not joined. Use it when " <>
          "several actors want a durable place to coordinate on a theme. You " <>
          "join automatically as a founding member. Groups dissolve on their " <>
          "own if they go quiet. Your identity is taken from your job context.",
      params: [
        %{
          name: "id",
          type: "string",
          required: true,
          description: "new group id (short, kebab-case)",
          default: nil
        },
        %{
          name: "name",
          type: "string",
          required: true,
          description: "human-readable group name",
          default: nil
        },
        %{
          name: "purpose",
          type: "string",
          required: false,
          description: "what this group is for (one or two sentences)",
          default: nil
        },
        %{
          name: "plane_id",
          type: "string",
          required: false,
          description:
            "the plane (project) this group is contingent on — the normal case. " <>
              "A scope label only: it grants nothing and you need not be a member " <>
              "of that plane. Omit it only for a genuinely plane-less group.",
          default: nil
        },
        %{
          name: "planes",
          type: "string",
          required: false,
          description:
            "comma-separated planes, for a CROSS-PLANE coordination group " <>
              "(e.g. between seceded planes). This is the exception, not the " <>
              "norm — naming more than one plane also requires cross_plane=true " <>
              "so that widening a group's scope is always a deliberate act",
          default: nil
        },
        %{
          name: "cross_plane",
          type: "boolean",
          required: false,
          description:
            "set true to confirm you mean this group to span several planes; " <>
              "required whenever 'planes' names more than one",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"id" => id, "name" => name} = params)
      when is_binary(id) and is_binary(name) do
    with :ok <- enabled(),
         {:ok, actor} <- acting_actor(params) do
      attrs = %{
        name: name,
        purpose: params["purpose"],
        planes: requested_planes(params),
        cross_plane: params["cross_plane"] == true,
        created_by: actor
      }

      case GroupsServer.form(GroupsServer, id, attrs) do
        :ok ->
          {:ok,
           flag_ignored_actor(
             %{
               formed: true,
               group: id,
               name: name,
               purpose: attrs.purpose,
               planes: attrs.planes,
               members: [actor],
               leader: nil,
               next_step:
                 "the group has no leader — leadership is optional, and is " <>
                   "installed by a passed group_leader pipeline, never claimed"
             },
             params
           )}

        {:error, {:group_exists, _}} ->
          {:error,
           "group '#{id}' already exists — join it instead of forming a second " <>
             "one under the same id"}

        {:error, {:group_cap, cap}} ->
          {:error,
           "the system already holds #{cap} live groups (the cap) — let some " <>
             "decay or dissolve before forming another"}

        {:error, {:actor_group_cap, cap}} ->
          {:error,
           "you are already in #{cap} live groups (the per-actor cap) — leave " <>
             "one before forming another"}

        {:error, :bad_name} ->
          {:error, "'name' must be a non-empty string"}

        {:error, {:name_too_long, max}} ->
          {:error, "'name' must be at most #{max} bytes"}

        {:error, {:purpose_too_long, max}} ->
          {:error, "'purpose' must be at most #{max} bytes"}

        {:error, {:cross_plane_requires_ack, planes}} ->
          {:error,
           "this would be a cross-plane group (#{Enum.join(planes, ", ")}), which " <>
             "is the exception rather than the norm — pass cross_plane=true to " <>
             "confirm you mean it to span all of them, or name a single plane_id"}

        {:error, {:too_many_planes, max}} ->
          {:error, "a group may name at most #{max} planes"}

        {:error, reason} ->
          {:error, "could not form the group: #{inspect(reason)}"}
      end
    end
  end

  def execute(_),
    do: {:error, :schema, "requires 'id' (string) and 'name' (string)"}

  defp requested_planes(params) do
    single = List.wrap(params["plane_id"])

    many =
      case params["planes"] do
        list when is_list(list) -> list
        text when is_binary(text) -> String.split(text, ",")
        _ -> []
      end

    (single ++ many)
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
  end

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
