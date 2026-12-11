# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.AgencyTally do
  @moduledoc """
  Reconciles actor agency levels with peer endorsement tallies. It finds endorsed, active or
  idle actors whose tally is higher than their recorded agency_level, and proposes graph
  patches that write the tally back as the new level. Actors that already have an open or
  unenacted patch for the same change are skipped, and each tick proposes at most a configured
  number of patches. Refusals are recorded to the event log. The module also builds waiver
  proposals and checks whether a waiver is currently permitted through the mandate gate.
  - tick/0 runs one scan and proposal pass, returning counts of examined, proposed, refused,
    and skipped actors.
  - divergences/0 lists actors whose endorsement tally exceeds their agency level.
  - propose_waived/5 proposes a level change under the agency quorum waiver action, with an
    optional justification.
  - waiver_standing?/4 and waiver_standing!/4 check whether a waiver is permitted for a
    proposer and actor, with the bang form raising on gate errors.
  - Configuration keys are :agency_tally_proposer and :agency_tally_max_per_tick.
  """

  require Logger

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{GraphPatch, PipelineServer}
  alias Crane.Mandate.Gate

  @waive_action "agency_quorum:waive"
  @eligible_statuses ~w(active idle)
  @default_max_per_tick 3
  @default_proposer "orchestrator:engine"

  @spec tick() :: %{
          required(:proposed | :refused | :skipped | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick do
    {targets, divergences} = scan()

    {fresh, already_open} =
      case divergences do
        [] ->
          {[], []}

        found ->
          pending = pending_agency_ids()
          Enum.split_with(found, fn %{id: id} -> not MapSet.member?(pending, id) end)
      end

    fresh
    |> Enum.take(max_per_tick())
    |> Enum.reduce(
      %{examined: targets, proposed: 0, refused: 0, skipped: length(already_open)},
      fn d, acc ->
        case propose(d) do
          {:ok, _} ->
            %{acc | proposed: acc.proposed + 1}

          {:error, reason} ->
            emit("agency_tally_refused", %{
              actor_id: d.id,
              from_level: d.agency_level,
              to_level: d.tally,
              reason: inspect(reason)
            })

            %{acc | refused: acc.refused + 1}
        end
      end
    )
  rescue
    e ->
      Logger.warning("[agency_tally] tick failed: #{Exception.message(e)}")
      %{proposed: 0, refused: 0, skipped: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[agency_tally] tick failed: #{inspect(reason)}")
      %{proposed: 0, refused: 0, skipped: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @spec divergences() :: [
          %{id: String.t(), agency_level: non_neg_integer(), tally: non_neg_integer()}
        ]
  def divergences do
    {_targets, divergences} = scan()
    divergences
  end

  defp scan do
    case EDS.agency_vote_targets() do
      [] ->
        {0, []}

      targets ->
        endorsed = MapSet.new(targets)

        EDS.list_actors()
        |> Enum.filter(&(&1.status in @eligible_statuses and MapSet.member?(endorsed, &1.id)))
        |> Enum.map(fn a ->
          %{id: a.id, agency_level: a.agency_level, tally: EDS.tally_agency(a.id)}
        end)
        |> Enum.filter(&(&1.tally > &1.agency_level))
        |> Enum.sort_by(& &1.id)
        |> then(&{length(targets), &1})
    end
  end

  defp propose(%{id: id, agency_level: from, tally: tally}) do
    GraphPatch.propose(%{
      requesting_actor: proposer(),
      rationale:
        "peer endorsements grant #{id} agency level #{tally}; the routed field still reads " <>
          "#{from}. agency_votes → agency_level write-back.",
      ops: [%{"op" => "set_agency", "id" => id, "level" => tally}]
    })
  end

  @spec pending_agency_ids() :: MapSet.t(String.t())
  def pending_agency_ids do
    PipelineServer.list()
    |> Enum.filter(
      &(&1.kind == :graph_patch and &1.status in [:open, :passed, :overridden] and
          is_nil(&1.enacted_at))
    )
    |> Enum.flat_map(fn p ->
      case Jason.decode(get_in(p.subject, ["patch_json"]) || "") do
        {:ok, %{"ops" => ops}} when is_list(ops) ->
          for op <- ops, is_map(op), op["op"] == "set_agency", is_binary(op["id"]), do: op["id"]

        _ ->
          []
      end
    end)
    |> MapSet.new()
  rescue
    e ->
      Crane.FailSoft.record("agency_tally.pending_agency_ids", e)
      MapSet.new()
  end

  def waive_action, do: @waive_action

  @spec propose_waived(String.t(), pos_integer(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def propose_waived(actor_id, level, rationale, proposer \\ @default_proposer, opts \\ [])
      when is_binary(actor_id) and is_integer(level) and is_binary(rationale) do
    attrs = %{
      requesting_actor: proposer,
      rationale: "agency quorum waived for #{actor_id} → level #{level}: " <> rationale,
      ops: [%{"op" => "set_agency", "id" => actor_id, "level" => level}]
    }

    attrs =
      case Keyword.get(opts, :justification) do
        j when is_binary(j) and j != "" -> Map.put(attrs, :waiver_justification, j)
        _ -> attrs
      end

    GraphPatch.propose(attrs)
  end

  @spec waiver_standing!(String.t() | nil, String.t(), pos_integer(), map()) :: boolean()
  def waiver_standing!(proposer, actor_id, level, ctx \\ %{}),
    do: waiver_standing(proposer, actor_id, level, true, ctx, [])

  @spec waiver_standing?(String.t() | nil, String.t(), pos_integer(), keyword()) :: boolean()
  def waiver_standing?(proposer, actor_id, level, opts \\ []),
    do: waiver_standing(proposer, actor_id, level, false, %{}, opts)

  defp waiver_standing(proposer, actor_id, level, record?, ctx, opts)
       when is_binary(proposer) and is_binary(actor_id) do
    since = Keyword.get(opts, :since)
    context = use_context(actor_id, level, ctx)

    case Gate.require(@waive_action, %{"actor" => actor_id}, proposer,
           record: false,
           channel: nil,
           revalidate: not record?,
           context: context
         ) do
      {:ok, {kind, _}} when kind in [:mandate, :privilege] ->
        cond do
          record? -> record_use(actor_id, proposer, context)
          not is_nil(since) -> continuous_since?(proposer, actor_id, since)
          true -> true
        end

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp waiver_standing(_proposer, _actor_id, _level, _record?, _ctx, _opts), do: false

  defp use_context(actor_id, level, ctx) do
    base = %{actor: actor_id, level: level}

    Enum.reduce([:rationale, :justification], base, fn k, acc ->
      case Map.get(ctx, k) do
        v when is_binary(v) and v != "" -> Map.put(acc, k, String.slice(v, 0, 400))
        _ -> acc
      end
    end)
  end

  defp record_use(actor_id, proposer, context) do
    case Gate.require(@waive_action, %{"actor" => actor_id}, proposer,
           record: true,
           channel: nil,
           context: context
         ) do
      {:ok, {kind, _}} when kind in [:mandate, :privilege] -> true
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp continuous_since?(proposer, actor_id, since) do
    case Crane.Mandate.PrivilegeRegistry.revoked_since(
           @waive_action,
           %{"actor" => actor_id},
           proposer,
           since
         ) do
      :none -> true
      _ -> false
    end
  end

  defp proposer,
    do: Application.get_env(:crane, :agency_tally_proposer, @default_proposer)

  defp max_per_tick,
    do: Application.get_env(:crane, :agency_tally_max_per_tick, @default_max_per_tick)

  defp emit(type, payload) do
    Crane.EventLog.append("graph_patch", type, payload)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
