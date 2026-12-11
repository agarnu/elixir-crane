# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GroupLeadership do
  @moduledoc """
  Runs leadership votes for a workgroup as pipelines. It opens three kinds of vote: opting a
  group into an elected leader, electing a leader from the roster, and a no-confidence vote
  that either rebukes the sitting leader or reverts the group to open democracy. Quorum is a
  simple majority of the roster, which must hold at least two members. Passed votes are
  enacted against the groups server at most once, and an enactment the groups server refuses
  is logged and returned as an error.

  - propose_opt_in/3, propose_election/4, propose_no_confidence/3: open a vote after
    membership and state checks.
  - enact/2: apply a passed vote to its group, once.
  - election_winner/1: pick the candidate with the most assents, with ties broken by listed
    order.
  - tick/1: enact all passed leadership pipelines and report counts.
  """

  require Logger

  alias Crane.Governance.{Pipeline, PipelineServer, Workgroup}
  alias Crane.GroupsServer

  @kinds [:group_leadership_opt_in, :group_leader, :group_leader_rebuke]

  @revert_alt "revert_to_open_democracy"
  @replace_alt "elect_replacement"
  @min_roster 2

  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @spec propose_opt_in(String.t(), String.t(), keyword()) ::
          {:ok, Pipeline.t()} | {:error, term()}
  def propose_opt_in(group_id, proposed_by, opts \\ []) do
    with {:ok, group} <- fetch_group(group_id, opts),
         :ok <- check_member(group, proposed_by),
         :ok <- check_roster_size(group),
         :ok <- Workgroup.check_constituted(group, opts),
         :ok <- check_not_opted_in(group),
         :ok <- check_no_open_pipeline(:group_leadership_opt_in, group_id, opts) do
      subject = %{
        "group" => group_id,
        "question" => "shall this group have an elected leader?",
        "roster_size" => length(group.members),
        "proposed_by" => proposed_by
      }

      open_pipeline(:group_leadership_opt_in, subject, proposed_by, group, opts)
    end
  end

  @spec propose_election(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, Pipeline.t()} | {:error, term()}
  def propose_election(group_id, candidate, proposed_by, opts \\ []) do
    rivals = Keyword.get(opts, :rivals, [])

    with {:ok, group} <- fetch_group(group_id, opts),
         :ok <- check_member(group, proposed_by),
         :ok <- check_roster_size(group),
         :ok <- Workgroup.check_constituted(group, opts),
         :ok <- check_opted_in(group),
         :ok <- check_no_sitting_leader(group_id, opts),
         :ok <- check_candidates(group, [candidate | List.wrap(rivals)]),
         :ok <- check_no_open_pipeline(:group_leader, group_id, opts) do
      subject = %{
        "group" => group_id,
        "candidate" => candidate,
        "roster_size" => length(group.members),
        "proposed_by" => proposed_by
      }

      alternatives = if rivals == [], do: [], else: Enum.uniq([candidate | rivals])

      open_pipeline(:group_leader, subject, proposed_by, group, opts, alternatives: alternatives)
    end
  end

  @spec propose_no_confidence(String.t(), String.t(), keyword()) ::
          {:ok, Pipeline.t()} | {:error, term()}
  def propose_no_confidence(group_id, proposed_by, opts \\ []) do
    with {:ok, group} <- fetch_group(group_id, opts),
         :ok <- check_member(group, proposed_by),
         {:ok, leader} <- fetch_sitting_leader(group_id, opts),
         :ok <- check_no_open_pipeline(:group_leader_rebuke, group_id, opts) do
      subject = %{
        "group" => group_id,
        "leader" => leader,
        "roster_size" => length(group.members),
        "proposed_by" => proposed_by
      }

      open_pipeline(:group_leader_rebuke, subject, proposed_by, group, opts,
        alternatives: [@replace_alt, @revert_alt]
      )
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
      %Pipeline{kind: kind, status: :passed, enacted_at: nil} = p when kind in @kinds -> {:ok, p}
      %Pipeline{kind: kind} when kind not in @kinds -> {:error, :not_a_group_leadership_pipeline}
      %Pipeline{enacted_at: at} when not is_nil(at) -> {:error, :already_enacted}
      %Pipeline{status: status} -> {:error, {:not_passed, status}}
      nil -> {:error, :not_found}
    end
  end

  defp apply_verdict(%Pipeline{kind: :group_leadership_opt_in} = p, opts) do
    group_id = p.subject["group"]

    case GroupsServer.open_leadership(groups_server(opts), group_id, pipeline: p.id) do
      :ok ->
        {:ok, %{kind: :group_leadership_opt_in, group: group_id, applied: :leadership_opened}}

      {:error, :leadership_already_opted_in} ->
        {:ok, %{kind: :group_leadership_opt_in, group: group_id, applied: :already_opted_in}}

      {:error, reason} ->
        applied_failed(p, reason)
    end
  end

  defp apply_verdict(%Pipeline{kind: :group_leader} = p, opts) do
    group_id = p.subject["group"]
    winner = election_winner(p)

    case GroupsServer.elect_leader(groups_server(opts), group_id, winner, pipeline: p.id) do
      :ok ->
        {:ok, %{kind: :group_leader, group: group_id, leader: winner, applied: :leader_elected}}

      {:error, reason} ->
        applied_failed(p, reason)
    end
  end

  defp apply_verdict(%Pipeline{kind: :group_leader_rebuke} = p, opts) do
    group_id = p.subject["group"]
    groups = groups_server(opts)

    if revert_outcome?(p) do
      case GroupsServer.revert_leadership(groups, group_id, pipeline: p.id) do
        :ok ->
          {:ok, %{kind: :group_leader_rebuke, group: group_id, applied: :leadership_reverted}}

        {:error, :leadership_not_opted_in} ->
          {:ok, %{kind: :group_leader_rebuke, group: group_id, applied: :already_reverted}}

        {:error, reason} ->
          applied_failed(p, reason)
      end
    else
      case GroupsServer.rebuke_leader(groups, group_id, pipeline: p.id) do
        :ok ->
          {:ok, %{kind: :group_leader_rebuke, group: group_id, applied: :leader_rebuked}}

        {:error, :no_leader} ->
          {:ok, %{kind: :group_leader_rebuke, group: group_id, applied: :seat_already_vacant}}

        {:error, reason} ->
          applied_failed(p, reason)
      end
    end
  end

  defp applied_failed(p, reason) do
    Logger.warning(
      "[group_leadership] pipeline #{p.id} (#{p.kind}) passed and was claimed, but applying " <>
        "it was refused: #{inspect(reason)} — the durable record holds the verdict; " <>
        "re-apply manually if it should still stand"
    )

    {:error, {:apply_refused, reason}}
  end

  @spec election_winner(Pipeline.t()) :: String.t()
  def election_winner(%Pipeline{kind: :group_leader} = p) do
    proposed = p.subject["candidate"]
    order = [proposed | p.alternatives] |> Enum.uniq()

    p
    |> Pipeline.effective_positions()
    |> Enum.filter(fn {_actor, rec} -> rec.stance == :assent end)
    |> Enum.map(fn {_actor, rec} -> rec.alternative || proposed end)
    |> Enum.frequencies()
    |> case do
      freq when map_size(freq) == 0 ->
        proposed

      freq ->
        freq
        |> Enum.max_by(fn {cand, count} ->
          {count, -(Enum.find_index(order, &(&1 == cand)) || length(order))}
        end)
        |> elem(0)
    end
  end

  defp revert_outcome?(%Pipeline{} = p) do
    assents =
      p
      |> Pipeline.effective_positions()
      |> Enum.filter(fn {_a, rec} -> rec.stance == :assent end)
      |> Enum.map(fn {_a, rec} -> rec.alternative end)

    revert = Enum.count(assents, &(&1 == @revert_alt))
    revert > 0 and revert * 2 > length(assents)
  end

  @spec tick(keyword()) :: %{
          required(:enacted | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick(opts \\ []) do
    mine =
      pipelines_server(opts) |> PipelineServer.list() |> Enum.filter(fn p -> p.kind in @kinds end)

    enacted =
      mine
      |> Enum.filter(fn p -> p.status == :passed and is_nil(p.enacted_at) end)
      |> Enum.count(fn p -> match?({:ok, _}, enact(p.id, opts)) end)

    %{examined: length(mine), enacted: enacted}
  rescue
    e ->
      Logger.warning("[group_leadership] tick failed: #{Exception.message(e)}")
      %{enacted: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[group_leadership] tick failed: #{inspect(reason)}")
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

  defp check_member(group, actor) do
    if actor in group.members, do: :ok, else: {:error, {:not_a_member, actor}}
  end

  defp check_roster_size(group) do
    if length(group.members) >= @min_roster,
      do: :ok,
      else: {:error, {:roster_too_small, @min_roster}}
  end

  defp check_not_opted_in(%{leadership_opted_in: true}),
    do: {:error, :leadership_already_opted_in}

  defp check_not_opted_in(_group), do: :ok

  defp check_opted_in(%{leadership_opted_in: true}), do: :ok
  defp check_opted_in(_group), do: {:error, :leadership_not_opted_in}

  defp check_candidates(group, candidates) do
    case Enum.reject(candidates, &(&1 in group.members)) do
      [] -> :ok
      outsiders -> {:error, {:candidate_not_a_member, outsiders}}
    end
  end

  defp check_no_sitting_leader(group_id, opts) do
    case GroupsServer.leader_of(groups_server(opts), group_id) do
      nil -> :ok
      leader -> {:error, {:leader_sitting, leader}}
    end
  end

  defp fetch_sitting_leader(group_id, opts) do
    case GroupsServer.leader_of(groups_server(opts), group_id) do
      nil -> {:error, :no_leader}
      leader -> {:ok, leader}
    end
  end

  defp check_no_open_pipeline(kind, group_id, opts) do
    pipelines_server(opts)
    |> PipelineServer.list()
    |> Enum.find(fn p ->
      p.kind == kind and p.status == :open and p.subject["group"] == group_id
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

  defp open_pipeline(kind, subject, proposed_by, group, opts, extra \\ []) do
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
      kind,
      subject,
      proposed_by,
      threshold: {:quorum, %{rule: :simple_majority, required: required}},
      scope: scope,
      alternatives: Keyword.get(extra, :alternatives, [])
    )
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
