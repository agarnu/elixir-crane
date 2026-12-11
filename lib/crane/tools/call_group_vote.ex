# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CallGroupVote do
  @moduledoc """
  Tool that opens a leadership ballot in a group on behalf of the acting job's actor. It
  supports three ballot kinds: opt_in, election, and no_confidence. It checks that the groups
  layer is enabled, takes the acting identity from the job context rather than from
  parameters, and turns governance errors into readable refusals. The ballot is created
  through GroupLeadership, and the result reports the pipeline id, electorate, and required
  threshold. Voting and enactment happen in other modules.

  - execute/1 validates the group and kind parameters and opens the ballot.
  - describe/0 returns the tool name, capabilities, and parameter schema.
  - manifest/0 declares the governance reach for this tool.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance])
  end

  alias Crane.ContextBuffer
  alias Crane.Governance.GroupLeadership
  alias Crane.Groups

  @impl true
  def describe do
    %{
      name: "call_group_vote",
      capabilities: ["group-leadership-vote", "election", "no-confidence-vote"],
      description:
        "Open a leadership vote in a group you belong to. kind='opt_in' asks " <>
          "the group whether it wants an elected leader at all; kind='election' " <>
          "(only after an opt-in has passed, and only while the seat is empty) " <>
          "proposes a candidate, with optional rivals; kind='no_confidence' " <>
          "(always available against a sitting leader) opens a ballot whose " <>
          "alternatives are 'elect_replacement' (vacate the seat, keep the " <>
          "role) and 'revert_to_open_democracy' (abolish the role). Members " <>
          "then vote with the cast_position tool on the returned pipeline id; " <>
          "a majority of the roster passes, and passed votes are enacted " <>
          "automatically. Your identity is taken from your job context.",
      params: [
        %{
          name: "group",
          type: "string",
          required: true,
          description: "the group id",
          default: nil
        },
        %{
          name: "kind",
          type: "string",
          required: true,
          description: "'opt_in', 'election', or 'no_confidence'",
          default: nil
        },
        %{
          name: "candidate",
          type: "string",
          required: false,
          description: "the proposed leader (required for kind='election')",
          default: nil
        },
        %{
          name: "rivals",
          type: "string",
          required: false,
          description:
            "optional comma-separated rival candidates for kind='election'; " <>
              "voters pick one via cast_position's 'alternative' param",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"group" => group, "kind" => kind} = params)
      when is_binary(group) and is_binary(kind) do
    with :ok <- enabled(),
         {:ok, actor} <- acting_actor(params) do
      case propose(kind, group, actor, params) do
        {:ok, pipeline} ->
          {:ok, flag_ignored_actor(opened(pipeline, group), params)}

        {:error, reason} ->
          {:error, refusal(reason)}
      end
    end
  end

  def execute(_),
    do: {:error, :schema, "requires 'group' (string) and 'kind' (string)"}

  defp propose("opt_in", group, actor, _params),
    do: GroupLeadership.propose_opt_in(group, actor)

  defp propose("election", group, actor, %{"candidate" => candidate} = params)
       when is_binary(candidate) and candidate != "" do
    case params["rivals"] do
      rivals when is_binary(rivals) -> propose_with_rivals(group, candidate, actor, rivals)
      _ -> GroupLeadership.propose_election(group, candidate, actor, rivals: [])
    end
  end

  defp propose("election", _group, _actor, _params),
    do: {:error, :candidate_required}

  defp propose("no_confidence", group, actor, _params),
    do: GroupLeadership.propose_no_confidence(group, actor)

  defp propose(other, _group, _actor, _params), do: {:error, {:unknown_kind, other}}

  defp propose_with_rivals(group, candidate, actor, rivals_raw) do
    rivals =
      rivals_raw
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    GroupLeadership.propose_election(group, candidate, actor, rivals: rivals)
  end

  defp opened(pipeline, group) do
    %{
      opened: true,
      pipeline: pipeline.id,
      kind: pipeline.kind,
      group: group,
      electorate: pipeline.scope.descriptor["roster"],
      required: threshold_required(pipeline),
      alternatives: pipeline.alternatives,
      next_step:
        "members vote with the cast_position tool: params {\"pipeline\": " <>
          "\"#{pipeline.id}\", \"stance\": \"assent\"} (add \"alternative\" to " <>
          "pick a rival or outcome); a majority of the roster passes, and " <>
          "passed votes are enacted automatically by the hourly sweep"
    }
  end

  defp threshold_required(%{threshold: {:quorum, %{required: n}}}), do: n
  defp threshold_required(_), do: nil

  defp refusal({:unknown_group, id}), do: "no group '#{id}' exists"

  defp refusal({:group_not_live, status}),
    do: "the group is #{status} — only live groups can vote"

  defp refusal({:not_a_member, actor}),
    do: "'#{actor}' is not a member of this group — only members may open its ballots"

  defp refusal({:roster_too_small, min}),
    do:
      "the roster has fewer than #{min} members — a group this small cannot " <>
        "hold an election; recruit via join_group first"

  defp refusal(:leadership_already_opted_in),
    do:
      "this group already opted in to leadership — propose an election " <>
        "(kind='election') if the seat is empty, or a no-confidence vote " <>
        "(kind='no_confidence') against the sitting leader"

  defp refusal(:leadership_not_opted_in),
    do:
      "this group has not opted in to leadership — it runs on open democracy " <>
        "+ stigmergy; open a kind='opt_in' ballot first"

  defp refusal({:leader_sitting, leader}),
    do:
      "'#{leader}' holds a live mandate — challenging a sitting leader is a " <>
        "no-confidence vote (kind='no_confidence'), not a fresh election"

  defp refusal(:no_leader),
    do: "this group has no sitting leader — nothing to hold a no-confidence vote against"

  defp refusal({:candidate_not_a_member, outsiders}),
    do:
      "candidate(s) #{inspect(outsiders)} are not members of this group — a " <>
        "leader must come from the roster"

  defp refusal({:vote_already_open, id}),
    do:
      "a ballot of this kind is already open for this group (pipeline " <>
        "'#{id}') — vote on it with cast_position instead of opening a rival"

  defp refusal(:candidate_required),
    do: "kind='election' requires a 'candidate' param naming a group member"

  defp refusal({:unknown_kind, other}),
    do: "unknown kind '#{other}' — use 'opt_in', 'election', or 'no_confidence'"

  defp refusal({:groups_unavailable, _} = r), do: "groups registry unavailable: #{inspect(r)}"
  defp refusal(:groups_unavailable), do: "groups registry unavailable"

  defp refusal({:pipelines_unavailable, _} = r),
    do: "governance pipelines unavailable: #{inspect(r)}"

  defp refusal(:pipelines_unavailable), do: "governance pipelines unavailable"

  defp refusal(reason), do: "could not open the vote: #{inspect(reason)}"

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
           "opening a group ballot requires attributable identity"}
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
