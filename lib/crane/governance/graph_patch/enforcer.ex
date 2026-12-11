# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GraphPatch.Enforcer do
  @moduledoc """
  Serialized GenServer that enforces a stored graph patch against the actor graph. It
  fingerprints the current snapshot against the patch's base version, rejects stale bases,
  revalidates the operations, then applies them in order and records the outcome on the
  graph_patch event stream. Supported operations cover retiring actors in ossify, supersede,
  or erase modes, restoring and admitting actors, setting agency levels, adding actors, and
  rewiring edges. If an operation fails partway, earlier operations remain applied and no
  rollback is attempted.
  - apply_patch/3 takes a patch reference, the patch record, and options. The :snapshot option
    overrides the graph snapshot used for the staleness check.
  """

  use GenServer
  require Logger

  alias Crane.Governance.ConnectionReroute
  alias Crane.Governance.GraphPatch
  alias Crane.Governance.GraphPatch.{Reconciler, Validator}
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.EventLog

  @event_stream "graph_patch"
  @call_timeout 300_000

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @spec apply_patch(String.t() | nil, map(), keyword()) :: {:ok, map()} | {:error, term()}
  def apply_patch(ref, record, opts \\ []) do
    GenServer.call(__MODULE__, {:apply, ref, record, opts}, @call_timeout)
  end

  @impl true
  def init(:ok), do: {:ok, %{}}

  @impl true
  def handle_call({:apply, ref, record, opts}, _from, state) do
    {:reply, do_apply(ref, record, opts), state}
  end

  defp do_apply(ref, record, opts) do
    with {:ok, %{"ops" => ops}} <- Jason.decode(record["patch_json"] || "") do
      snapshot = Keyword.get_lazy(opts, :snapshot, &GraphPatch.graph_snapshot/0)
      current = Validator.fingerprint(snapshot, ops)
      expected = record["base_version"]

      cond do
        current != expected ->
          emit("graph_patch_stale", %{ref: ref, expected: expected, current: current})
          {:error, {:stale_base, %{expected: expected, current: current}}}

        true ->
          case Validator.validate(ops, snapshot,
                 artifact_exists?: &GraphPatch.artifact_exists?/1,
                 agency_tally: &Crane.ExpertiseDirectoryServer.tally_agency/1,
                 quorum_waiver: GraphPatch.revalidation_waiver(ref),
                 proposer: record["requesting_actor"]
               ) do
            {:ok, %{summary: summary}} ->
              apply_ops(ref, record, ops, summary)

            {:error, {:invalid_patch, reasons}} ->
              {:error, {:revalidation_failed, reasons}}
          end
      end
    else
      _ -> {:error, :patch_unreadable}
    end
  end

  defp apply_ops(ref, record, ops, summary) do
    result =
      ops
      |> Enum.zip(summary)
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {{op, effect}, index}, {:ok, applied} ->
        case apply_op(op, ref) do
          :ok -> {:cont, {:ok, applied ++ [effect]}}
          {:error, reason} -> {:halt, {:error, {index, reason, applied}}}
        end
      end)

    case result do
      {:ok, applied} ->
        emit("graph_patch_enacted", %{
          ref: ref,
          requesting_actor: record["requesting_actor"],
          op_count: length(ops),
          summary: Jason.encode!(applied)
        })

        ops
        |> Enum.filter(&(is_map(&1) and &1["op"] == "retire_actor" and &1["mode"] == "erase"))
        |> Enum.each(fn op ->
          Crane.Mandate.Gate.complete(
            "graph_patch:erase",
            %{"actor" => op["actor"] || op["id"]},
            record["requesting_actor"],
            reason: "erase of #{op["id"]} enacted (#{ref || "direct"})"
          )
        end)

        if is_binary(ref) do
          case GraphPatch.gate().mark_enacted(ref) do
            :ok ->
              :ok

            {:error, reason} ->
              Logger.warning(
                "[graph_patch] mark_enacted(#{ref}) failed post-apply: #{inspect(reason)}"
              )
          end
        end

        {:ok, %{mode: :enforce, applied: true, summary: applied}}

      {:error, {index, reason, applied}} ->
        Logger.error(
          "[graph_patch] enforce failed at op #{index} (#{inspect(reason)}); " <>
            "#{length(applied)} op(s) already applied — NO automatic rollback"
        )

        emit("graph_patch_enforce_failed", %{
          ref: ref,
          requesting_actor: record["requesting_actor"],
          op_index: index,
          reason: inspect(reason),
          applied: Jason.encode!(applied)
        })

        {:error, {:enforce_failed, %{op_index: index, reason: reason, applied: applied}}}
    end
  end

  defp apply_op(%{"op" => "retire_actor", "id" => id} = op, ref) do
    case Map.get(op, "mode", "ossify") do
      "ossify" -> ossify(id, ref)
      "supersede" -> supersede(id, op["superseded_by"], ref)
      "erase" -> erase(id, ref)
    end
  end

  defp apply_op(%{"op" => "restore_actor", "id" => id}, ref), do: restore(id, ref)

  defp apply_op(%{"op" => "admit_actor", "id" => id}, ref), do: admit(id, ref)

  defp apply_op(%{"op" => "set_agency", "id" => id, "level" => level}, ref),
    do: set_agency(id, level, ref)

  defp apply_op(%{"op" => "add_actor", "id" => id} = op, ref), do: add_actor(id, op, ref)

  defp apply_op(%{"op" => "bulk_rewire"} = op, ref), do: bulk_rewire(op, ref)

  defp apply_op(%{"op" => "rewire_neighborhood"} = op, ref) do
    adds = Map.get(op, "add", [])
    removes = Map.get(op, "remove", [])

    with :ok <-
           each_ok(adds, fn [a, b] ->
             with :ok <- add_edge_half(a, b),
                  :ok <- add_edge_half(b, a) do
               EDS.lift_edge_suppression(a, b, %{source: source(ref), reason: "rewire_add"})
             end
           end) do
      each_ok(removes, fn [a, b] ->
        with :ok <- drop_edge_half(a, b),
             :ok <- drop_edge_half(b, a) do
          EDS.suppress_edge(a, b, %{source: source(ref), reason: "rewire_remove"})
        end
      end)
    end
  end

  defp bulk_rewire(op, ref) do
    target = op["target"]
    redirect = Map.get(op, "redirect_to")

    case Validator.resolve_scope(op["scope"], target, &live_neighbors/1) do
      {:ok, sources} ->
        each_ok(sources, fn referrer -> dereference(referrer, target, redirect, ref) end)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp dereference(referrer, target, redirect, ref) do
    with :ok <- drop_edge_half(referrer, target),
         :ok <- drop_edge_half(target, referrer),
         :ok <-
           EDS.suppress_edge(referrer, target, %{source: source(ref), reason: "bulk_rewire"}) do
      if redirect do
        with :ok <- add_edge_half(referrer, redirect),
             :ok <- add_edge_half(redirect, referrer) do
          EDS.lift_edge_suppression(referrer, redirect, %{
            source: source(ref),
            reason: "bulk_rewire_redirect"
          })
        end
      else
        :ok
      end
    end
  end

  defp live_neighbors(id) do
    case EDS.get_soul(id) do
      nil -> []
      soul -> Map.get(soul, :neighborhood, [])
    end
  end

  defp ossify(id, ref) do
    soul = EDS.get_soul(id) || %{}
    prior = Map.get(soul, :status, "active")

    case EDS.governance_update(id, %{
           status: "ossified",
           prior_status: prior,
           neighborhood: [],
           connections: nil
         }) do
      :ok ->
        case ConnectionReroute.dispatch(id, ref) do
          [] ->
            :ok

          requests ->
            emit("connection_reroute_requested", %{
              ref: ref,
              retiree: id,
              request_count: length(requests),
              addressees: requests |> Enum.map(& &1["addressee"]) |> Enum.uniq() |> Enum.sort()
            })

            :ok
        end

      error ->
        error
    end
  end

  defp admit(id, ref) do
    soul = EDS.get_soul(id) || %{}
    agency = Map.get(soul, :agency_level, 0)
    module = Map.get(soul, :module)

    updates =
      if is_nil(module) and agency == 0,
        do: %{status: "active", agency_level: 1},
        else: %{status: "active"}

    with :ok <- EDS.governance_update(id, updates) do
      Crane.EventLog.append("governance", "actor_admitted", %{
        actor_id: id,
        ref: ref,
        source: source(ref),
        from_status: Map.get(soul, :status, "shadow"),
        agency_level: Map.get(updates, :agency_level, agency),
        capabilities: Map.get(soul, :capabilities, [])
      })

      Crane.Orchestrator.Engine.reconsider("actor_admitted:#{id}")

      :ok
    end
  end

  defp set_agency(id, level, ref) do
    soul = EDS.get_soul(id) || %{}
    from = Map.get(soul, :agency_level, 0)

    tally = EDS.tally_agency(id)

    with :ok <- EDS.governance_update(id, %{agency_level: level}) do
      EventLog.append("governance", "agency_level_set", %{
        actor_id: id,
        ref: ref,
        source: source(ref),
        from_level: from,
        to_level: level,
        tally: tally,
        waived: level > tally,
        became_routable: from == 0 and is_nil(Map.get(soul, :module))
      })

      :ok
    end
  end

  defp restore(id, ref) do
    soul = EDS.get_soul(id) || %{}
    prior = Map.get(soul, :prior_status) || "active"

    with :ok <- EDS.governance_update(id, %{status: prior, prior_status: nil}) do
      EDS.list_suppressed_edges()
      |> Enum.filter(fn {{a, b}, _meta} -> id == a or id == b end)
      |> each_ok(fn {{a, b}, _meta} ->
        EDS.lift_edge_suppression(a, b, %{source: source(ref), reason: "restore"})
      end)
    end
  end

  defp supersede(id, successor, ref) do
    retiree = EDS.get_soul(id) || %{}
    succ_soul = EDS.get_soul(successor) || %{}

    inherited_neighbors =
      retiree |> Map.get(:neighborhood, []) |> List.delete(successor) |> List.delete(id)

    cap_union =
      Enum.uniq(Map.get(succ_soul, :capabilities, []) ++ Map.get(retiree, :capabilities, []))

    succ_neighborhood =
      succ_soul
      |> Map.get(:neighborhood, [])
      |> List.delete(id)
      |> Kernel.++(inherited_neighbors)
      |> Enum.uniq()

    with {:ok, _recon} <- Reconciler.reconcile(id, successor, ref),
         :ok <-
           EDS.governance_update(successor, %{
             capabilities: cap_union,
             neighborhood: succ_neighborhood
           }),
         :ok <-
           each_ok(inherited_neighbors, fn nb ->
             move_edge_half(nb, id, successor)
           end),
         _dropped = EDS.drop_connections_to(id, %{source: source(ref), reason: "supersede"}),
         :ok <- EDS.deregister(id) do
      remove_actor_dir(id)
    end
  end

  defp erase(id, ref) do
    soul = EDS.get_soul(id) || %{}
    neighbors = Map.get(soul, :neighborhood, [])

    with :ok <- each_ok(neighbors, fn nb -> drop_edge_half(nb, id) end),
         _dropped = EDS.drop_connections_to(id, %{source: source(ref), reason: "erase"}),
         :ok <- EDS.deregister(id) do
      remove_actor_dir(id)
    end
  end

  defp add_actor(id, op, ref) do
    overrides = Map.get(op, "overrides", %{})
    neighbors = Map.get(overrides, "neighborhood", [])

    with {:ok, attrs, body} <- read_from_artifact(op["from"]),
         attrs =
           attrs
           |> Map.merge(Map.new(overrides, fn {k, v} -> {String.to_atom(k), v} end))
           |> Map.put(:id, id),
         {:ok, _path} <- EDS.create_actor(id, attrs, body) do
      each_ok(neighbors, fn nb ->
        with :ok <- add_edge_half(nb, id) do
          EDS.lift_edge_suppression(id, nb, %{source: source(ref), reason: "add_actor"})
        end
      end)
    end
  end

  defp read_from_artifact(%{"kind" => "branch", "actor" => actor, "branch" => branch}) do
    path = Path.join([EDS.actors_root(), actor, "versions", "#{branch}.md"])
    read_artifact_file(path)
  end

  defp read_from_artifact(%{"kind" => "template", "actor" => actor}) do
    path = Path.join([EDS.actors_root(), actor, "soul.md"])
    read_artifact_file(path)
  end

  defp read_from_artifact(from), do: {:error, {:bad_from, from}}

  defp read_artifact_file(path) do
    with {:ok, content} <- File.read(path),
         {:ok, fm} <- EDS.read_soul_file(path) do
      {_fm_str, body} = Crane.SkillForge.split_frontmatter_body(content)
      {:ok, fm, String.trim(body)}
    else
      {:error, reason} -> {:error, {:from_unreadable, reason}}
    end
  end

  defp add_edge_half(owner, neighbor) do
    case EDS.get_soul(owner) do
      nil ->
        {:error, {:unknown_actor, owner}}

      soul ->
        current = Map.get(soul, :neighborhood, [])

        if neighbor in current,
          do: :ok,
          else: EDS.governance_update(owner, %{neighborhood: [neighbor | current]})
    end
  end

  defp drop_edge_half(owner, neighbor) do
    case EDS.get_soul(owner) do
      nil ->
        :ok

      soul ->
        current = Map.get(soul, :neighborhood, [])

        if neighbor in current,
          do: EDS.governance_update(owner, %{neighborhood: List.delete(current, neighbor)}),
          else: :ok
    end
  end

  defp move_edge_half(owner, from, to) do
    case EDS.get_soul(owner) do
      nil ->
        :ok

      soul ->
        current = Map.get(soul, :neighborhood, [])
        updated = current |> List.delete(from) |> then(&if(to in &1, do: &1, else: [to | &1]))

        if updated == current,
          do: :ok,
          else: EDS.governance_update(owner, %{neighborhood: updated})
    end
  end

  defp remove_actor_dir(id) do
    root = EDS.actors_root()
    dir = Path.join(root, id)

    if File.dir?(dir) do
      case File.rm_rf(dir) do
        {:ok, _} -> :ok
        {:error, reason, file} -> {:error, {:rm_failed, reason, file}}
      end
    else
      :ok
    end
  end

  defp each_ok(enum, fun) do
    Enum.reduce_while(enum, :ok, fn item, :ok ->
      case fun.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp emit(type, payload) do
    EventLog.append(@event_stream, type, payload)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp source(ref), do: "graph_patch:#{ref || "unrefed"}"
end
