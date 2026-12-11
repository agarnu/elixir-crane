# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GroupRescope do
  @moduledoc """
  Governs what happens to a group when one of its planes dissolves. The module opens a member
  vote among the group's roster, choosing between rescoping the group to its remaining planes
  and dissolving the group entirely. Once a vote has passed, it applies the verdict to the
  groups server once and notifies the roster when the group is dissolved. Failures to apply
  are logged, and the pipeline record keeps the verdict.
  - propose_for_dissolution/3 opens the vote for a group that is open or dormant, has a
    non-empty roster, and has no other open vote.
  - enact/2 applies a passed, not-yet-enacted verdict and marks it enacted.
  - dissolve_outcome?/1 returns true when more than half of the assenting votes name dissolve.
  - tick/1 enacts every passed, unenacted group rescope pipeline and reports counts.
  """

  require Logger

  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.GroupsServer
  alias Crane.StatusChangeNotifier

  @kind :group_rescope
  @rescope_alt "rescope"
  @dissolve_alt "dissolve"
  @system_proposer "system:plane_dissolution"

  @spec kind() :: atom()
  def kind, do: @kind

  @spec propose_for_dissolution(String.t(), String.t(), keyword()) ::
          {:ok, Pipeline.t()} | {:error, term()}
  def propose_for_dissolution(group_id, dead_plane, opts \\ [])
      when is_binary(group_id) and is_binary(dead_plane) do
    with {:ok, group} <- fetch_group(group_id, opts),
         :ok <- check_roster(group),
         :ok <- check_no_open_pipeline(group_id, opts) do
      subject = %{
        "group" => group_id,
        "plane" => dead_plane,
        "action" => "rescope_or_dissolve",
        "remaining_planes" => Keyword.get(opts, :remaining_live_planes, []),
        "roster_size" => length(group.members),
        "reason" => Keyword.get(opts, :reason, "plane_dissolved")
      }

      open_pipeline(subject, group, opts)
    end
  end

  @spec enact(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def enact(pipeline_id, opts \\ []) when is_binary(pipeline_id) do
    pipelines = pipelines_server(opts)

    with {:ok, p} <- fetch_passed(pipelines, pipeline_id),
         {:ok, _} <- PipelineServer.enact(pipelines, pipeline_id) do
      apply_verdict(p, opts)
    end
  end

  defp fetch_passed(pipelines, pipeline_id) do
    case PipelineServer.get(pipelines, pipeline_id) do
      %Pipeline{kind: @kind, status: :passed, enacted_at: nil} = p -> {:ok, p}
      %Pipeline{kind: kind} when kind != @kind -> {:error, :not_a_group_rescope_pipeline}
      %Pipeline{enacted_at: at} when not is_nil(at) -> {:error, :already_enacted}
      %Pipeline{status: status} -> {:error, {:not_passed, status}}
      nil -> {:error, :not_found}
    end
  end

  defp apply_verdict(%Pipeline{} = p, opts) do
    group_id = p.subject["group"]
    dead_plane = p.subject["plane"]

    if dissolve_outcome?(p) do
      apply_dissolve(p, group_id, dead_plane, opts)
    else
      apply_rescope(p, group_id, dead_plane, opts)
    end
  end

  defp apply_rescope(p, group_id, dead_plane, opts) do
    case GroupsServer.rescope(groups_server(opts), group_id, dead_plane,
           pipeline: p.id,
           by: @system_proposer,
           reason: "rescope_vote"
         ) do
      :ok ->
        {:ok, %{kind: @kind, group: group_id, applied: :rescoped, dropped_plane: dead_plane}}

      {:error, {:plane_not_declared, _}} ->
        {:ok, %{kind: @kind, group: group_id, applied: :already_rescoped}}

      {:error, {:group_not_live, status}} ->
        {:ok, %{kind: @kind, group: group_id, applied: {:group_already_gone, status}}}

      {:error, reason} ->
        applied_failed(p, reason)
    end
  end

  defp apply_dissolve(p, group_id, dead_plane, opts) do
    groups = groups_server(opts)
    members = roster_of(groups, group_id)

    case GroupsServer.dissolve(groups, group_id,
           by: @system_proposer,
           pipeline: p.id,
           reason: "plane_dissolution_vote"
         ) do
      :ok ->
        notify_dissolved(group_id, dead_plane, members, opts)

        {:ok,
         %{kind: @kind, group: group_id, applied: :dissolved, members_notified: length(members)}}

      {:error, {:group_not_live, status}} ->
        {:ok, %{kind: @kind, group: group_id, applied: {:group_already_gone, status}}}

      {:error, reason} ->
        applied_failed(p, reason)
    end
  end

  defp notify_dissolved(group_id, dead_plane, members, opts) do
    notify_fn =
      Keyword.get(opts, :notify_fn, fn actors, change_type, fact, reason ->
        StatusChangeNotifier.notify_all(actors, change_type, fact, reason,
          source: "system:group_rescope"
        )
      end)

    notify_fn.(
      members,
      "group_dissolved",
      "Group '#{group_id}' was dissolved by member vote.",
      "Its plane '#{dead_plane}' dissolved, and a majority of the roster chose full " <>
        "dissolution over rescoping to the remaining planes. Your other groups and " <>
        "neighbourhood connections are untouched."
    )
  rescue
    e -> Logger.warning("[group_rescope] member notification failed: #{Exception.message(e)}")
  catch
    :exit, why -> Logger.warning("[group_rescope] member notification failed: #{inspect(why)}")
  end

  defp applied_failed(p, reason) do
    Logger.warning(
      "[group_rescope] pipeline #{p.id} passed and was claimed, but applying it was " <>
        "refused: #{inspect(reason)} — the durable record holds the verdict; " <>
        "re-apply manually if it should still stand"
    )

    {:error, {:apply_refused, reason}}
  end

  @spec dissolve_outcome?(Pipeline.t()) :: boolean()
  def dissolve_outcome?(%Pipeline{} = p) do
    assents =
      p
      |> Pipeline.effective_positions()
      |> Enum.filter(fn {_a, rec} -> rec.stance == :assent end)
      |> Enum.map(fn {_a, rec} -> rec.alternative end)

    dissolve = Enum.count(assents, &(&1 == @dissolve_alt))
    dissolve > 0 and dissolve * 2 > length(assents)
  end

  @spec tick(keyword()) :: %{
          required(:enacted | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick(opts \\ []) do
    mine =
      pipelines_server(opts) |> PipelineServer.list() |> Enum.filter(fn p -> p.kind == @kind end)

    enacted =
      mine
      |> Enum.filter(fn p -> p.status == :passed and is_nil(p.enacted_at) end)
      |> Enum.count(fn p -> match?({:ok, _}, enact(p.id, opts)) end)

    %{examined: length(mine), enacted: enacted}
  rescue
    e ->
      Logger.warning("[group_rescope] tick failed: #{Exception.message(e)}")
      %{enacted: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[group_rescope] tick failed: #{inspect(reason)}")
      %{enacted: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp fetch_group(group_id, opts) do
    case GroupsServer.get(groups_server(opts), group_id) do
      nil -> {:error, {:unknown_group, group_id}}
      %{status: status} = group when status in [:open, :dormant] -> {:ok, group}
      %{status: status} -> {:error, {:group_not_live, status}}
    end
  rescue
    e -> {:error, {:groups_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :groups_unavailable}
  end

  defp check_roster(%{members: []}), do: {:error, :empty_roster}
  defp check_roster(_group), do: :ok

  defp check_no_open_pipeline(group_id, opts) do
    pipelines_server(opts)
    |> PipelineServer.list()
    |> Enum.find(fn p ->
      p.kind == @kind and p.status == :open and p.subject["group"] == group_id
    end)
    |> case do
      nil -> :ok
      p -> {:error, {:vote_already_open, p.id}}
    end
  rescue
    e -> {:error, {:pipelines_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :pipelines_unavailable}
  end

  defp open_pipeline(subject, group, opts) do
    roster = group.members
    required = div(length(roster), 2) + 1

    scope = %{
      descriptor: %{
        "resolver" => "group_members",
        "electorate" => "roster",
        "group" => group.id,
        "roster" => roster
      },
      member?: fn a -> a in roster end
    }

    note_activity(group.id, opts)

    PipelineServer.propose(
      pipelines_server(opts),
      @kind,
      subject,
      @system_proposer,
      threshold: {:quorum, %{rule: :simple_majority, required: required}},
      scope: scope,
      alternatives: [@rescope_alt, @dissolve_alt]
    )
  end

  defp roster_of(groups, group_id) do
    case GroupsServer.get(groups, group_id) do
      %{members: members} when is_list(members) -> members
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("group_rescope.roster_of", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("group_rescope.roster_of", {:exit, reason})
      []
  end

  defp note_activity(group_id, opts) do
    GroupsServer.note_activity(groups_server(opts), group_id)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp pipelines_server(opts), do: Keyword.get(opts, :pipelines, PipelineServer)
  defp groups_server(opts), do: Keyword.get(opts, :groups, GroupsServer)
end
