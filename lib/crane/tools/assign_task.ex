# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.AssignTask do
  @moduledoc """
  Implements the assign_task tool, which addresses an existing actor-role board item to a
  named assignee. Mode 'ask' is open to any actor, and the assignee may decline. Mode 'assign'
  requires authority, granted by a group leader mandate limited to the item's planes, by a
  configured role list, or by a passed task_assignment pipeline that covers exactly one item
  and assignee. Before addressing, the module checks that the item is actor work, not
  terminal, not claimed by someone else, and not addressed elsewhere. It takes the acting
  actor from the job context rather than from parameters, and it builds the refusal messages
  and scope notes attached to a grant.
  - execute/1 validates the params and performs the addressing
  - describe/0 returns the tool schema, including the mode, note and pipeline params
  - manifest/0 declares the reach the tool needs
  - The :task_assignment_authorities application env key overrides the default role list
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:governance, :governance_read, :board_write, :board_read, :registry_read]
    )
  end

  alias Crane.AddressBoard
  alias Crane.ContextBuffer
  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.GroupsServer

  @default_authorities ["orchestrator:engine", "operator", "engineer"]

  @impl true
  def describe do
    %{
      name: "assign_task",
      capabilities: ["assign-task", "task-addressing"],
      description:
        "Address an existing board item to another actor. Use mode 'ask' to " <>
          "ask a peer (no authority needed — they may decline, and you will " <>
          "see the refusal rather than silence). Use mode 'assign' if you have " <>
          "authority: you are an elected leader of a group the assignee " <>
          "belongs to, or you hold a passed task_assignment pipeline (pass its " <>
          "id). You cannot assign work that is already claimed or already " <>
          "addressed to someone else, and you cannot create new work with this " <>
          "tool. A leader mandate reaches only work within its group's own " <>
          "planes: an item labelled with another plane is refused. Your " <>
          "identity is taken from your job context.",
      params: [
        %{
          name: "item",
          type: "string",
          required: true,
          description: "the board item id to address (e.g. 'task-123')",
          default: nil
        },
        %{
          name: "assignee",
          type: "string",
          required: true,
          description: "the actor id to address it to",
          default: nil
        },
        %{
          name: "mode",
          type: "string",
          required: false,
          description: "'assign' (requires authority) or 'ask' (a request a peer may decline)",
          default: "ask"
        },
        %{
          name: "note",
          type: "string",
          required: false,
          description: "why you are assigning/asking — the addressee sees this",
          default: nil
        },
        %{
          name: "pipeline",
          type: "string",
          required: false,
          description: "id of a passed task_assignment pipeline authorising this assignment",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"item" => item_id, "assignee" => assignee} = params)
      when is_binary(item_id) and item_id != "" and is_binary(assignee) and assignee != "" do
    with {:ok, actor} <- acting_actor(params),
         {:ok, mode} <- parse_mode(params["mode"]),
         :ok <- not_self(actor, assignee, mode),
         {:ok, item} <- fetch(item_id),
         :ok <- addressable(item, assignee),
         {:ok, authority} <- authorize(mode, actor, assignee, item_id, item, params["pipeline"]) do
      record =
        %{
          "by" => actor,
          "mode" => to_string(mode),
          "via" => authority.via,
          "note" => params["note"]
        }
        |> put_scope_note(authority)

      case AddressBoard.address(item_id, assignee, record) do
        {:ok, updated} ->
          finish(authority, %{
            assigned: true,
            item: item_id,
            assignee: assignee,
            mode: to_string(mode),
            authority: authority.via,
            title: updated["title"],
            declinable: true,
            next_step:
              "#{assignee} will see this in the addressed_to_me section of " <>
                "governance_board and may claim it or decline it"
          })
          |> put_result_scope_note(authority)
          |> flag_ignored_actor(params)
          |> then(&{:ok, &1})

        {:error, {:already_addressed, who}} ->
          {:error, "item '#{item_id}' is already addressed to '#{who}'"}

        {:error, {:already_claimed, who}} ->
          {:error, "item '#{item_id}' is already claimed by '#{who}'"}

        {:error, :terminal} ->
          {:error, "item '#{item_id}' is finished — there is nothing to assign"}

        {:error, :not_found} ->
          {:error, "item '#{item_id}' not found on the board"}
      end
    end
  end

  def execute(_),
    do:
      {:error, :schema,
       "requires 'item' (string: an existing board item id) and 'assignee' (string: an actor id)"}

  defp authorize(:ask, _actor, _assignee, _item_id, _item, _pipeline),
    do: {:ok, %{via: "peer_ask", pipeline: nil}}

  defp authorize(:assign, _actor, assignee, item_id, _item, pipeline) when is_binary(pipeline) do
    case PipelineServer.get(pipeline) do
      %Pipeline{kind: :task_assignment, status: :passed, enacted_at: spent} when spent != nil ->
        {:error,
         "pipeline '#{pipeline}' was already enacted at #{spent} — a passed vote " <>
           "authorises one assignment, not a standing mandate"}

      %Pipeline{kind: :task_assignment, status: :passed, subject: subject} ->
        cond do
          subject["item"] != item_id ->
            {:error,
             "pipeline '#{pipeline}' authorises assigning '#{subject["item"]}', not " <>
               "'#{item_id}' — a passed vote is spendable only on what was voted"}

          subject["assignee"] != assignee ->
            {:error,
             "pipeline '#{pipeline}' authorises assigning to '#{subject["assignee"]}', " <>
               "not to '#{assignee}'"}

          true ->
            {:ok, %{via: "pipeline:#{pipeline}", pipeline: pipeline}}
        end

      %Pipeline{kind: :task_assignment, status: status} ->
        {:error, "pipeline '#{pipeline}' has not passed (status: #{status})"}

      %Pipeline{kind: kind} ->
        {:error, "pipeline '#{pipeline}' is a #{kind} pipeline, not a task_assignment"}

      nil ->
        {:error, "no pipeline '#{pipeline}'"}
    end
  end

  defp authorize(:assign, actor, assignee, _item_id, item, _pipeline) do
    if role_authority?(actor) do
      {:ok, %{via: "role:#{actor}", pipeline: nil}}
    else
      case group_authority(actor, assignee) do
        {:ok, group_id} -> group_scoped_grant(actor, group_id, item)
        {:error, reason} -> {:error, refusal(reason, assignee)}
      end
    end
  end

  defp group_scoped_grant(actor, group_id, item) do
    grant = %{via: "group_leader:#{group_id}", pipeline: nil}
    group_planes = group_planes(group_id)

    case {item_planes(item), group_planes} do
      {[], _} ->
        {:ok, maybe_scope_note(grant, actor, group_id, group_planes)}

      {_item_planes, :unavailable} ->
        {:error, refusal(:groups_unavailable, nil)}

      {item_planes, group_planes} ->
        if Enum.any?(item_planes, &(&1 in group_planes)) do
          {:ok, grant}
        else
          {:error, out_of_scope(item, item_planes, group_id, group_planes)}
        end
    end
  end

  defp out_of_scope(item, item_planes, group_id, group_planes) do
    declared =
      case group_planes do
        [] -> "declares no planes at all"
        planes -> "is contingent on #{inspect(planes)}"
      end

    "item '#{item["id"]}' belongs to plane(s) #{inspect(item_planes)}, and the group " <>
      "you lead ('#{group_id}') #{declared} — a leader mandate coordinates its own " <>
      "group's work, not another plane's. Use mode 'ask' instead, " <>
      "or have the item's own plane assign it."
  end

  defp maybe_scope_note(grant, actor, group_id, group_planes) do
    if leader_pairing?(actor, group_id) do
      grant
    else
      Map.put(
        grant,
        :scope_note,
        "item declares no plane, and '#{actor}' carries no group_scope pairing for " <>
          "'#{group_id}' in its role.md — assigned, but recorded as outside any declared " <>
          "scope. The group #{scope_phrase(group_planes)}; the item should be relevant " <>
          "to it."
      )
    end
  end

  defp scope_phrase(:unavailable), do: "scope could not be read"
  defp scope_phrase([]), do: "declares no planes"
  defp scope_phrase(planes), do: "is contingent on #{inspect(planes)}"

  defp leader_pairing?(actor, group_id) do
    Crane.ActorRole.leads_group?(
      Crane.ExpertiseDirectoryServer.actors_root(),
      actor,
      group_id
    )
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp item_planes(item) do
    raw =
      case Map.get(item, "planes") do
        nil -> List.wrap(Map.get(item, "plane"))
        planes -> List.wrap(planes)
      end

    raw
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map(&String.trim/1)
    |> Enum.uniq()
  end

  defp group_planes(group_id) do
    case GroupsServer.get(GroupsServer, group_id) do
      %{planes: planes} when is_list(planes) -> planes
      _ -> :unavailable
    end
  rescue
    _ -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  defp put_scope_note(record, %{scope_note: note}), do: Map.put(record, "scope_note", note)
  defp put_scope_note(record, _authority), do: record

  defp put_result_scope_note(result, %{scope_note: note}), do: Map.put(result, :scope_note, note)
  defp put_result_scope_note(result, _authority), do: result

  defp group_authority(actor, assignee) do
    GroupsServer.assignment_authority(GroupsServer, actor, assignee)
  rescue
    _ -> {:error, :groups_unavailable}
  catch
    :exit, _ -> {:error, :groups_unavailable}
  end

  defp role_authority?(actor) do
    actor in Application.get_env(:crane, :task_assignment_authorities, @default_authorities)
  end

  defp refusal(:not_a_leader, assignee),
    do:
      "you have no authority to assign work: you are not the elected leader of any " <>
        "group, and '#{assignee}' is not yours to direct. Use mode 'ask' instead — a " <>
        "peer request they may accept or decline."

  defp refusal(:lease_expired, _assignee),
    do:
      "your leader mandate has expired — mandates are leased and lapse without " <>
        "re-election, which is deliberate. Use mode 'ask', or stand for re-election " <>
        "(a group_leader pipeline)."

  defp refusal(:group_not_open, _assignee),
    do:
      "the group you lead is dormant — a mandate whose group has gone quiet does " <>
        "not direct anyone. Use mode 'ask'."

  defp refusal({:not_your_member, assignee}, _assignee),
    do:
      "'#{assignee}' is not a member of any group you lead — leader authority " <>
        "reaches your own volunteers and nobody else. Use mode 'ask'."

  defp refusal(:groups_unavailable, _assignee),
    do:
      "your leader mandate cannot be verified right now (the groups registry is " <>
        "unavailable) — refused rather than assumed. Use mode 'ask'."

  defp refusal(other, _assignee), do: "not authorised to assign: #{inspect(other)}"
  defp finish(%{pipeline: nil}, result), do: result

  defp finish(%{pipeline: pipeline}, result) do
    case PipelineServer.enact(PipelineServer, pipeline) do
      {:ok, _} ->
        result

      {:error, reason} ->
        Map.put(
          result,
          :warning,
          "the assignment is recorded, but pipeline '#{pipeline}' could not be " <>
            "marked enacted (#{inspect(reason)}) — it may be re-spendable"
        )
    end
  end

  defp fetch(item_id) do
    case AddressBoard.get(item_id) do
      nil -> {:error, "item '#{item_id}' not found on the board"}
      item -> {:ok, item}
    end
  rescue
    _ -> {:error, "the coordination board is unavailable"}
  catch
    :exit, _ -> {:error, "the coordination board is unavailable"}
  end

  defp addressable(item, assignee) do
    cond do
      Map.get(item, "role") != "actor" ->
        {:error,
         "item '#{item["id"]}' is not actor work (role: #{inspect(item["role"])}) — " <>
           "only role 'actor' items can be addressed to actors"}

      Map.get(item, "addressee") not in [nil, assignee] ->
        {:error,
         "item '#{item["id"]}' is already addressed to '#{item["addressee"]}' — " <>
           "assignments cannot be re-routed away from their addressee"}

      AddressBoard.terminal_status?(item["status"]) ->
        {:error, "item '#{item["id"]}' is #{item["status"]} — there is nothing to assign"}

      is_binary(item["claimed_by"]) and item["claimed_by"] != assignee ->
        {:error,
         "item '#{item["id"]}' is already claimed by '#{item["claimed_by"]}' — " <>
           "assigning it elsewhere would take live work from its holder"}

      true ->
        :ok
    end
  end

  defp parse_mode(nil), do: {:ok, :ask}
  defp parse_mode(""), do: {:ok, :ask}
  defp parse_mode("ask"), do: {:ok, :ask}
  defp parse_mode("assign"), do: {:ok, :assign}

  defp parse_mode(other),
    do: {:error, :schema, "'mode' must be 'assign' or 'ask', got: #{inspect(other)}"}

  defp not_self(actor, actor, _mode),
    do:
      {:error,
       "you cannot assign work to yourself — use claim_task to take it, or " <>
         "pick_up_task to work on it without taking it"}

  defp not_self(_actor, _assignee, _mode), do: :ok

  defp acting_actor(%{"__job_id__" => job_id}) when is_binary(job_id) do
    case job_actor_id(job_id) do
      actor when is_binary(actor) and actor != "" ->
        {:ok, actor}

      _ ->
        {:error, :unattributable,
         "cannot resolve the acting actor from this job's context — " <>
           "directing another actor's work requires attributable identity"}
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
