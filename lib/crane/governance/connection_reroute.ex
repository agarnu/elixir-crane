# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.ConnectionReroute do
  @moduledoc """
  Builds and dispatches governance work items for connections that point at a retired actor.
  When an actor is retired, incoming connections with obliging functions cannot be discharged,
  so this module creates one pending item per holder, and per plane when planes bind the
  holder. Each item records the lost capabilities, candidate actors that still hold them, and
  whether a tutor or orphaned-ward status determines who must act. Connections are never
  severed here; the items ask for a reroute, a replacement, or a revocation.
  - requests_for/2 gathers incoming connections, tutors, planes and candidates for a retiree.
  - build_requests/1 turns a prepared context map into sorted request attributes.
  - dispatch/2 creates address board items for requests not already pending.
  - source_id/3 builds the deterministic key used for deduplication.
  """

  require Logger

  alias Crane.{AddressBoard, Connections, PlaneResolver}
  alias Crane.ExpertiseDirectoryServer, as: EDS
  @max_candidates 5

  @spec source_id(String.t(), String.t(), String.t() | nil) :: String.t()
  def source_id(retiree, holder, plane_id) do
    "connection-reroute:#{retiree}:#{holder}:#{plane_id || "global"}"
  end

  @spec build_requests(map()) :: [map()]
  def build_requests(ctx) when is_map(ctx) do
    retiree = Map.fetch!(ctx, :retiree)
    incoming = Map.get(ctx, :incoming, %{})
    planes_by_holder = Map.get(ctx, :planes_by_holder, %{})

    incoming
    |> Enum.flat_map(fn {holder, arcs} ->
      obliging =
        arcs
        |> Enum.filter(fn {function, _scope} -> Connections.obliges_target?(function) end)
        |> Enum.sort()

      cond do
        holder == retiree -> []
        obliging == [] -> []
        true -> requests_for_holder(ctx, retiree, holder, obliging, planes_by_holder)
      end
    end)
    |> Enum.sort_by(& &1["source_id"])
  end

  defp requests_for_holder(ctx, retiree, holder, obliging, planes_by_holder) do
    case Map.get(planes_by_holder, holder) || [] do
      [] -> [build_attrs(ctx, retiree, holder, obliging, nil)]
      plane_ids -> Enum.map(plane_ids, &build_attrs(ctx, retiree, holder, obliging, &1))
    end
  end

  defp build_attrs(ctx, retiree, holder, obliging, plane_id) do
    lost = Map.get(ctx, :lost_capabilities, [])
    candidates = Map.get(ctx, :candidates, [])
    ref = Map.get(ctx, :ref)
    tutor = Map.get(Map.get(ctx, :tutors_by_holder, %{}), holder)
    rendered = Enum.map(obliging, fn {function, scope} -> "#{function}=#{scope}" end)
    arcs = Enum.join(rendered, "/")
    orphan? = holder in Map.get(ctx, :orphaned_wards, [])

    %{
      "title" => "Reroute #{arcs} connection: #{holder} → #{retiree} (retired)",
      "role" => if(orphan?, do: "user", else: "actor"),
      "addressee" => if(orphan?, do: nil, else: tutor || holder),
      "holder" => holder,
      "tutor" => tutor,
      "orphaned_ward" => orphan?,
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => source_id(retiree, holder, plane_id),
      "plane_id" => plane_id,
      "retiree" => retiree,
      "arcs" => rendered,
      "lost_capabilities" => lost,
      "candidates" => candidates,
      "governance_ref" => ref,
      "context" =>
        "#{retiree} was retired (ossified#{ref_suffix(ref)}). #{owner_phrase(holder, tutor, orphan?)} " <>
          "#{arcs} connection to it survives on record but is now dormant: an ossified actor " <>
          "never acts again, so the obligation it carried cannot be discharged. The connection " <>
          "was NOT severed — governance does not sever connections on retirement." <>
          capabilities_clause(lost) <>
          candidates_clause(candidates) <>
          plane_clause(plane_id, orphan?) <>
          orphan_clause(holder, orphan?),
      "next_step" =>
        "Decide and implement a routing-or-replacement plan for #{possessive(holder, tutor, orphan?)} " <>
          "#{arcs} connection to #{retiree}#{plane_suffix(plane_id)}: reroute the obligation to " <>
          "another actor, propose a replacement connection, or revoke it if the function is no " <>
          "longer needed." <> orphan_next_step(holder, orphan?),
      "tags" => ["crane", "governance", "connections", "retirement"]
    }
  end

  defp ref_suffix(nil), do: ""
  defp ref_suffix(ref), do: ", graph_patch #{ref}"
  defp owner_phrase(holder, _tutor, true), do: "Orphaned ward #{holder}'s"
  defp owner_phrase(_holder, nil, _orphan?), do: "Your"
  defp owner_phrase(holder, _tutor, _orphan?), do: "Your ward #{holder}'s"

  defp possessive(holder, _tutor, true), do: "#{holder}'s"
  defp possessive(_holder, nil, _orphan?), do: "your"
  defp possessive(holder, _tutor, _orphan?), do: "#{holder}'s"

  defp orphan_clause(_holder, false), do: ""

  defp orphan_clause(holder, true),
    do:
      " This reached YOU rather than an actor because #{holder} is non-agentic and has no " <>
        "live tutor — its tutor is unset, retired, or no longer resolves — so there is no " <>
        "actor in the system that can decide it."

  defp orphan_next_step(_holder, false), do: ""

  defp orphan_next_step(holder, true),
    do:
      " Alternatively, give #{holder} a tutor and the decision goes back to the system: an " <>
        "agentic actor may claim the vacant slot directly via " <>
        "`EDS.assign_tutor/3`, or a contested slot can be moved by a " <>
        "`Crane.Governance.TutorTransfer` proposal."

  defp capabilities_clause([]), do: ""

  defp capabilities_clause(caps),
    do: " Capabilities lost with it: #{Enum.join(caps, ", ")}."

  defp candidates_clause([]),
    do: " No other registered actor currently holds its capabilities."

  defp candidates_clause(candidates),
    do: " Actors still holding those capabilities: #{Enum.join(candidates, ", ")}."

  defp plane_clause(nil, true),
    do: " This request is unscoped — no active plane binds the holder directly."

  defp plane_clause(nil, _orphan?),
    do: " This request is unscoped — no active plane binds you directly."

  defp plane_clause(plane_id, _orphan?), do: " Scoped to plane #{plane_id}."

  defp plane_suffix(nil), do: ""
  defp plane_suffix(plane_id), do: " under plane #{plane_id}"

  @spec requests_for(String.t(), String.t() | nil) :: [map()]
  def requests_for(retiree, ref \\ nil) when is_binary(retiree) do
    incoming = EDS.connections_to(retiree)
    lost = EDS.get_soul(retiree) |> soul_capabilities()

    holders = Map.keys(incoming)
    tutors = holders |> Map.new(&{&1, EDS.tutor(&1)}) |> reject_nil_values()

    build_requests(%{
      retiree: retiree,
      incoming: incoming,
      planes_by_holder: Map.new(holders, &{&1, PlaneResolver.planes_for_actor(&1)}),
      tutors_by_holder: tutors,
      orphaned_wards: Enum.filter(holders, &orphaned_ward?(&1, tutors)),
      lost_capabilities: lost,
      candidates: candidates(retiree, lost),
      ref: ref
    })
  end

  defp orphaned_ward?(holder, tutors) do
    not Map.has_key?(tutors, holder) and cannot_decide?(EDS.get_soul(holder))
  end

  defp cannot_decide?(nil), do: false

  defp cannot_decide?(soul) do
    lapsed_tutor? = is_binary(Map.get(soul, :tutor)) and Map.get(soul, :tutor) != ""
    module_backed? = not is_nil(Map.get(soul, :module))

    lapsed_tutor? or module_backed?
  end

  @spec dispatch(String.t(), String.t() | nil) :: [map()]
  def dispatch(retiree, ref \\ nil) when is_binary(retiree) do
    pending =
      AddressBoard.all_pending()
      |> Enum.map(&Map.get(&1, "source_id"))
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    retiree
    |> requests_for(ref)
    |> Enum.reject(&MapSet.member?(pending, &1["source_id"]))
    |> Enum.flat_map(&create_item/1)
  rescue
    e ->
      Logger.warning("[connection_reroute] dispatch(#{retiree}) failed: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Logger.warning("[connection_reroute] dispatch(#{retiree}) exited: #{inspect(reason)}")
      []
  end

  defp reject_nil_values(map), do: Map.reject(map, fn {_k, v} -> is_nil(v) end)

  defp soul_capabilities(nil), do: []

  defp soul_capabilities(soul),
    do: soul |> Map.get(:capabilities, []) |> Enum.filter(&is_binary/1)

  defp candidates(retiree, capabilities) do
    capabilities
    |> Enum.flat_map(&EDS.who_knows/1)
    |> Enum.reject(&(&1.id == retiree or &1.status not in ~w(active idle)))
    |> Enum.map(& &1.id)
    |> Enum.uniq()
    |> Enum.take(@max_candidates)
  end

  defp create_item(attrs) do
    case AddressBoard.create(attrs) do
      {:ok, item} ->
        [item]

      {:error, reason} ->
        Logger.warning(
          "[connection_reroute] create failed for #{attrs["source_id"]}: #{inspect(reason)}"
        )

        []
    end
  end
end
