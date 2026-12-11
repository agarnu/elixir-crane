# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GraphPatch do
  @moduledoc """
  Governance module for structural changes to the actor graph. It validates proposed graph
  operations against a snapshot of the current graph, opens a review pipeline through a
  configurable gate, and enacts approved patches later. Enactment re-checks the base
  fingerprint and re-validates the ops, so a patch against a changed graph is refused. Events
  go to the graph_patch stream. The mode setting observe records intended changes without
  applying them, enforce hands them to an enforcer, and off disables proposals and enactment.

  - propose/2 validates ops and opens a review pipeline through the gate.
  - enact/2 re-validates an approved patch and applies it according to mode.
  - tick/1 enacts passed patches and lapses those that cannot be enacted.
  - mode/0 and gate/0 read the :graph_patch_mode and :graph_patch_gate settings.
  - lapse_after_refusals/0 sets how many refusals trigger a lapse.
  """

  require Logger

  alias Crane.Governance.GraphPatch.Validator
  alias Crane.ExpertiseDirectoryServer
  alias Crane.EventLog

  @event_stream "graph_patch"

  @spec tick(keyword()) :: %{
          required(:enacted | :refused | :lapsed | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick(opts \\ []) do
    mine = Enum.filter(Crane.Governance.PipelineServer.list(), &(&1.kind == :graph_patch))

    mine
    |> Enum.filter(fn p -> p.status == :passed and is_nil(p.enacted_at) end)
    |> Enum.reduce(%{examined: length(mine), enacted: 0, refused: 0, lapsed: 0}, fn p, acc ->
      case enact(p.id) do
        {:ok, _} ->
          %{acc | enacted: acc.enacted + 1}

        {:error, reason} ->
          case terminal(p, reason, opts) do
            {:lapse, why} ->
              case lapse(p, why, reason) do
                :ok ->
                  %{acc | lapsed: acc.lapsed + 1}

                {:error, _} ->
                  emit("graph_patch_tick_refused", %{ref: p.id, reason: inspect(reason)})
                  %{acc | refused: acc.refused + 1}
              end

            :retry ->
              emit("graph_patch_tick_refused", %{ref: p.id, reason: inspect(reason)})
              %{acc | refused: acc.refused + 1}
          end
      end
    end)
  rescue
    e ->
      Logger.warning("[graph_patch] tick failed: #{Exception.message(e)}")
      %{enacted: 0, refused: 0, lapsed: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[graph_patch] tick failed: #{inspect(reason)}")
      %{enacted: 0, refused: 0, lapsed: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @default_lapse_after 24

  @spec lapse_after_refusals() :: pos_integer()
  def lapse_after_refusals,
    do: Application.get_env(:crane, :graph_patch_lapse_after_refusals, @default_lapse_after)

  @spec terminal(Crane.Governance.Pipeline.t(), term(), keyword()) :: {:lapse, term()} | :retry
  def terminal(p, reason, opts \\ []) do
    case revoked_standing(p, reason, Keyword.take(opts, [:privilege_table])) do
      {:revoked, info} ->
        {:lapse, {:standing_revoked, info}}

      :none ->
        if lapsable?(reason) do
          count = refusal_count(p.id, opts) + 1

          if count >= lapse_after_refusals(),
            do:
              {:lapse,
               {:unenactable, %{refusals: count, last_reason: inspect(reason, limit: 20)}}},
            else: :retry
        else
          :retry
        end
    end
  end

  defp lapsable?({:stale_base, _}), do: true
  defp lapsable?({:revalidation_failed, _}), do: true
  defp lapsable?(:patch_unreadable), do: true
  defp lapsable?(_), do: false

  defp revoked_standing(
         %{subject: subject, proposed_at: since},
         {:revalidation_failed, reasons},
         opts
       )
       when is_list(reasons) do
    proposer = subject["requesting_actor"]

    locks =
      Enum.flat_map(reasons, fn
        {:agency_not_tallied, id, _level, _tally} ->
          [{Crane.Governance.AgencyTally.waive_action(), %{"actor" => id}}]

        {:erase_not_authorized, _proposer} ->
          for %{"op" => "retire_actor", "mode" => "erase"} = op <- decoded_ops(subject),
              do: {"graph_patch:erase", %{"actor" => op["actor"] || op["id"]}}

        _ ->
          []
      end)

    Enum.find_value(locks, :none, fn {action, instance} ->
      table = Keyword.get(opts, :privilege_table, Crane.Mandate.PrivilegeRegistry.table())

      case Crane.Mandate.PrivilegeRegistry.revoked_since(action, instance, proposer, since,
             table: table
           ) do
        {:revoked, priv} ->
          {:revoked,
           %{
             privilege: priv.id,
             action: action,
             instance: instance,
             proposer: proposer,
             proposed_at: since,
             revoked_at: priv.revoked_at,
             revoked_by: priv.revoked_by,
             revoked_reason: priv.revoked_reason
           }}

        _ ->
          nil
      end
    end)
  rescue
    _ -> :none
  end

  defp revoked_standing(_p, _reason, _opts), do: :none

  defp decoded_ops(subject) do
    case Jason.decode(subject["patch_json"] || "") do
      {:ok, %{"ops" => ops}} when is_list(ops) -> Enum.filter(ops, &is_map/1)
      _ -> []
    end
  end

  defp refusal_count(ref, opts) do
    case Keyword.get(opts, :refusal_count) do
      fun when is_function(fun, 1) ->
        fun.(ref)

      nil ->
        EventLog.recent(@event_stream, 2_000)
        |> Enum.count(fn e ->
          type = Map.get(e, :type) || Map.get(e, "type")
          payload = Map.get(e, :payload) || Map.get(e, "payload") || %{}
          type == "graph_patch_tick_refused" and (payload["ref"] || payload[:ref]) == ref
        end)
    end
  rescue
    e ->
      Crane.FailSoft.record("graph_patch.refusal_count", e)
      0
  end

  defp lapse(p, why, last_reason) do
    case Crane.Governance.PipelineServer.lapse(
           Crane.Governance.PipelineServer,
           p.id,
           "graph_patch:tick",
           inspect(why, limit: 40, printable_limit: 1_000)
         ) do
      {:ok, _} ->
        emit("graph_patch_lapsed", %{
          ref: p.id,
          requesting_actor: p.subject["requesting_actor"],
          why: inspect(why, limit: 40, printable_limit: 1_000),
          last_refusal: inspect(last_reason, limit: 20)
        })

        Logger.warning("[graph_patch] LAPSED #{p.id}: #{inspect(why, limit: 20)}")
        surface_lapse(p, why)
        :ok

      {:error, _} = err ->
        err
    end
  end

  defp surface_lapse(p, why) do
    Crane.Attention.needs_clarification(%{
      question:
        "Graph patch #{p.id} (proposed by #{p.subject["requesting_actor"]}) PASSED but has LAPSED: " <>
          lapse_line(why) <> " It will not be enacted, and its pipeline is now `lapsed`.",
      default_action:
        "Nothing, if the change is no longer wanted. Otherwise re-propose it under the proposer's current standing.",
      context: %{pipeline_id: p.id, why: inspect(why, limit: 20, printable_limit: 400)}
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp lapse_line({:standing_revoked, i}),
    do:
      "the standing it was proposed under (#{i.privilege}, #{i.action} #{inspect(i.instance)}) was revoked " <>
        "by #{i.revoked_by} at #{i.revoked_at}, after the proposal at #{i.proposed_at}."

  defp lapse_line({:unenactable, i}),
    do: "refused #{i.refusals} times since it passed; last refusal #{i.last_reason}."

  defp lapse_line(other), do: "#{inspect(other, limit: 20, printable_limit: 400)}."

  @spec revalidation_waiver(String.t() | nil) :: (String.t() | nil, String.t(), pos_integer() ->
                                                    boolean())
  def revalidation_waiver(ref) do
    since = proposed_at(ref)

    fn proposer, actor, level ->
      Crane.Governance.AgencyTally.waiver_standing?(proposer, actor, level, since: since)
    end
  end

  defp proposed_at(ref) when is_binary(ref) do
    case Crane.Governance.PipelineServer.get(Crane.Governance.PipelineServer, ref) do
      %{proposed_at: at} -> at
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp proposed_at(_), do: nil

  @spec mode() :: :observe | :enforce | :off
  def mode, do: Application.get_env(:crane, :graph_patch_mode, :observe)

  @spec gate() :: module()
  def gate, do: Application.get_env(:crane, :graph_patch_gate, __MODULE__.Gate.Arbiter)

  @spec propose(map(), keyword()) :: {:ok, map()} | {:error, term()}
  def propose(attrs, opts \\ []) do
    attrs = atomize_top_level(attrs)

    with :ok <- mode_allows_proposals(),
         {:ok, requesting_actor} <- require_field(attrs, :requesting_actor),
         {:ok, ops} <- require_field(attrs, :ops) do
      snapshot = Keyword.get_lazy(opts, :snapshot, &graph_snapshot/0)
      rationale = to_string(Map.get(attrs, :rationale, ""))
      justification = Map.get(attrs, :waiver_justification)

      case Validator.validate(ops, snapshot,
             artifact_exists?: &artifact_exists?/1,
             agency_tally: &Crane.ExpertiseDirectoryServer.tally_agency/1,
             quorum_waiver: fn proposer, actor, level ->
               Crane.Governance.AgencyTally.waiver_standing!(proposer, actor, level, %{
                 rationale: rationale,
                 justification: justification
               })
             end,
             proposer: requesting_actor
           ) do
        {:ok, %{summary: summary, warnings: warnings}} ->
          base = Validator.fingerprint(snapshot, ops)

          record =
            %{
              "requesting_actor" => requesting_actor,
              "rationale" => rationale,
              "op_count" => length(ops),
              "base_version" => base,
              "patch_json" => Jason.encode!(%{"ops" => ops})
            }
            |> then(fn r ->
              if is_binary(justification) and justification != "",
                do: Map.put(r, "waiver_justification", justification),
                else: r
            end)

          open_fn = Keyword.get(opts, :open, &gate().propose/1)

          case open_fn.(record) do
            {:ok, %{ref: ref, routed_to: routed_to, status: status}} ->
              emit("graph_patch_proposed", %{
                ref: ref,
                requesting_actor: requesting_actor,
                op_count: length(ops),
                base_version: base,
                routed_to: routed_to
              })

              {:ok,
               %{
                 ref: ref,
                 routed_to: routed_to,
                 status: status,
                 base_version: base,
                 summary: summary,
                 warnings: warnings
               }}

            {:error, _} = err ->
              err
          end

        {:error, {:invalid_patch, reasons}} = err ->
          emit("graph_patch_rejected", %{
            requesting_actor: requesting_actor,
            op_count: length(ops),
            reasons: inspect(reasons)
          })

          err
      end
    end
  end

  @spec enact(String.t() | map(), keyword()) :: {:ok, map()} | {:error, term()}
  def enact(ref_or_record, opts \\ [])

  def enact(ref, opts) when is_binary(ref) do
    case gate().fetch(ref) do
      {:ok, %{status: :approved, record: record}} -> do_enact(ref, record, opts)
      {:ok, %{status: :rejected}} -> {:error, :rejected}
      {:ok, %{status: :pending}} -> {:error, :not_approved}
      {:error, _} = err -> err
    end
  end

  def enact(record, opts) when is_map(record), do: do_enact(nil, record, opts)

  defp do_enact(ref, record, opts) do
    with {:ok, %{"ops" => ops}} <- Jason.decode(record["patch_json"] || "") do
      snapshot = Keyword.get_lazy(opts, :snapshot, &graph_snapshot/0)
      current = Validator.fingerprint(snapshot, ops)
      expected = record["base_version"]

      cond do
        current != expected ->
          emit("graph_patch_stale", %{ref: ref, expected: expected, current: current})
          {:error, {:stale_base, %{expected: expected, current: current}}}

        true ->
          case Validator.validate(ops, snapshot,
                 artifact_exists?: &artifact_exists?/1,
                 agency_tally: &Crane.ExpertiseDirectoryServer.tally_agency/1,
                 quorum_waiver: revalidation_waiver(ref),
                 proposer: record["requesting_actor"]
               ) do
            {:ok, %{summary: summary}} ->
              dispatch_enact(ref, record, summary, opts)

            {:error, {:invalid_patch, reasons}} ->
              {:error, {:revalidation_failed, reasons}}
          end
      end
    else
      _ -> {:error, :patch_unreadable}
    end
  end

  defp dispatch_enact(ref, record, summary, opts) do
    case mode() do
      :observe ->
        emit("graph_patch_would_enact", %{
          ref: ref,
          requesting_actor: record["requesting_actor"],
          op_count: record["op_count"],
          summary: Jason.encode!(summary)
        })

        if is_binary(ref), do: gate().mark_enacted(ref)
        {:ok, %{mode: :observe, applied: false, summary: summary}}

      :enforce ->
        Crane.Governance.GraphPatch.Enforcer.apply_patch(ref, record, opts)

      :off ->
        {:error, :graph_patch_disabled}
    end
  end

  @spec graph_snapshot() :: Validator.snapshot()
  def graph_snapshot do
    ExpertiseDirectoryServer.neighborhood_topology()
    |> Map.new(fn {id, neighbors} ->
      soul = ExpertiseDirectoryServer.get_soul(id) || %{}

      base = %{
        status: soul_field(soul, :status, "active"),
        capabilities: soul_field(soul, :capabilities, []),
        neighborhood: MapSet.new(neighbors),
        agency_level: soul_field(soul, :agency_level, 0),
        module: soul_field(soul, :module, nil)
      }

      node =
        case soul_field(soul, :prior_status, nil) do
          nil -> base
          prior -> Map.put(base, :prior_status, prior)
        end

      {id, node}
    end)
  end

  @doc false
  def artifact_exists?(%{"kind" => "branch", "actor" => actor, "branch" => branch}),
    do: ExpertiseDirectoryServer.get_soul(actor, branch) != nil

  def artifact_exists?(%{"kind" => "template", "actor" => actor}),
    do: ExpertiseDirectoryServer.get_soul(actor) != nil

  def artifact_exists?(_), do: false

  defp mode_allows_proposals do
    if mode() == :off, do: {:error, :graph_patch_disabled}, else: :ok
  end

  defp emit(type, payload) do
    EventLog.append(@event_stream, type, payload)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp soul_field(soul, key, default),
    do: Map.get(soul, key, Map.get(soul, to_string(key), default))

  defp atomize_top_level(map) do
    Map.new(map, fn
      {k, v} when is_binary(k) -> {String.to_atom(k), v}
      {k, v} -> {k, v}
    end)
  end

  defp require_field(attrs, key) do
    case Map.get(attrs, key) do
      nil -> {:error, {:missing_field, key}}
      value -> {:ok, value}
    end
  end

  defmodule Gate do
    @moduledoc false

    @type record :: map()

    @callback propose(record()) :: {:ok, map()} | {:error, term()}

    @callback fetch(String.t()) ::
                {:ok, %{status: :approved | :rejected | :pending, record: record()}}
                | {:error, term()}

    @callback mark_enacted(String.t() | nil) :: :ok | {:error, term()}

    defmodule AutoApprove do
      @moduledoc false
      @behaviour Crane.Governance.GraphPatch.Gate

      @impl true
      def propose(_record), do: {:ok, %{ref: nil, routed_to: "none", status: :approved}}

      @impl true
      def fetch(_ref), do: {:error, :no_record}

      @impl true
      def mark_enacted(_ref), do: :ok
    end

    defmodule Arbiter do
      @moduledoc false
      @behaviour Crane.Governance.GraphPatch.Gate

      alias Crane.Governance.{PipelineServer, Pipeline}

      @quorum_of_one {:quorum, %{rule: :simple_majority, required: 1}}

      @impl true
      def propose(record) do
        case Crane.Governance.Admission.operator_signoff_reasons(record) do
          [] ->
            arbiter = arbiter_for(record["requesting_actor"])
            open(record, arbiter, %{"arbiter" => arbiter})

          signoff ->
            {:error,
             {:privileged_admission_needs_vote,
              %{
                reasons: signoff,
                door:
                  "a standing-privilege holder is admitted through Crane.Governance.Admission.request/3 " <>
                    "(the admit_actor tool): the electorate votes first, then " <>
                    "#{Crane.Mandate.PrivilegeGrant.ratifier()} ratifies — a quorum-of-one graph patch would seat the ratifier alone"
              }}}
        end
      end

      defp open(record, arbiter, descriptor) do
        case PipelineServer.propose(
               PipelineServer,
               :graph_patch,
               record,
               record["requesting_actor"] || "unknown",
               threshold: @quorum_of_one,
               scope: %{
                 descriptor: descriptor,
                 member?: fn a -> a == arbiter end
               }
             ) do
          {:ok, pipeline} ->
            notify(pipeline, arbiter)
            {:ok, %{ref: pipeline.id, routed_to: arbiter, status: :pending}}

          {:error, _} = err ->
            err
        end
      end

      @impl true
      def fetch(ref) when is_binary(ref) do
        case PipelineServer.get(ref) do
          %Pipeline{kind: :graph_patch, status: status, subject: subject} ->
            {:ok, %{status: map_status(status), record: subject}}

          %Pipeline{} ->
            {:error, :not_graph_patch}

          nil ->
            {:error, :not_found}
        end
      end

      @impl true
      def mark_enacted(ref) when is_binary(ref) do
        case PipelineServer.enact(ref) do
          {:ok, _} -> :ok
          {:error, _} = err -> err
        end
      end

      defp arbiter_for(proposer) do
        arbiter = Application.get_env(:crane, :graph_patch_arbiter, Crane.Principals.responsible())

        if proposer == arbiter do
          Application.get_env(:crane, :graph_patch_conflict_arbiter, "operator")
        else
          arbiter
        end
      end

      defp map_status(:passed), do: :approved
      defp map_status(:rejected), do: :rejected
      defp map_status(_), do: :pending

      defp notify(pipeline, arbiter) do
        subject = pipeline.subject

        Crane.Attention.blocked(%{
          question:
            "Graph-patch proposal pipeline #{pipeline.id}: #{subject["op_count"]} structural " <>
              "op(s) on the actor graph, proposed by #{subject["requesting_actor"]} — " <>
              "rationale: #{String.slice(subject["rationale"] || "", 0, 200)}. " <>
              "Review the ops (GET /governance/pipelines, subject.patch_json). " <>
              Crane.Attention.decide_hint(pipeline.id, arbiter) <> " A passed patch is enacted at once.",
          context: %{
            pipeline_id: pipeline.id,
            op_count: subject["op_count"],
            base_version: subject["base_version"]
          },
          to: arbiter
        })

        :ok
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end
  end
end
