# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GraphPatch.Validator do
  @moduledoc """
  Validates graph patches, which are lists of operations on a snapshot of actor nodes, before
  they are applied. Validation runs a shape pass that checks operation names, count limits,
  identifiers, retire modes, erase reasons, and rules that span several operations, then an
  apply pass once the shape is valid. The module also computes fingerprints over the nodes a
  patch touches, reports which identifiers a patch touches, and folds operations over a
  snapshot. It owns the list of known operations and the limits on agency level, retire modes,
  and erase reasons.
  - validate/3 returns an ok tuple or an invalid_patch error. The maximum operation count
    comes from the graph_patch_max_ops application setting, which defaults to 8.
  - fingerprint/1 and fingerprint/2 hash node status and neighborhood data for the whole
    snapshot or only the touched nodes.
  - touched_ids/1 lists the actor identifiers a patch affects, or returns the global marker
    when it affects everything.
  - apply_ops/2 applies a list of operations to a snapshot.
  - resolve_scope/3 resolves an actors or neighbors scope into identifiers.
  """

  alias Crane.Governance.PermissionTable

  @known_ops ~w(add_actor admit_actor set_agency retire_actor restore_actor rewire_neighborhood bulk_rewire)
  @max_agency_level 4
  @retire_modes ~w(ossify supersede erase)
  @erase_reasons ~w(subverted malicious cascading broken test security)
  @ack_roles ~w(orchestrator neighborhood)
  @actor_id_re ~r/^[a-z0-9][a-z0-9_-]*$/
  @scope_kinds ~w(actors neighbors)
  @future_scope_kinds ~w(plane graph global)

  @type snapshot :: %{optional(String.t()) => map()}

  @spec validate(map() | list(), snapshot(), keyword()) ::
          {:ok, map()} | {:error, {:invalid_patch, [term()]}}
  def validate(patch, snapshot, opts \\ [])

  def validate(%{"ops" => ops}, snapshot, opts), do: validate(ops, snapshot, opts)

  def validate(ops, snapshot, opts) when is_list(ops) do
    max_ops = Keyword.get(opts, :max_ops, Application.get_env(:crane, :graph_patch_max_ops, 8))

    shape_errors = shape_pass(ops, max_ops, opts)

    if shape_errors != [] do
      {:error, {:invalid_patch, shape_errors}}
    else
      apply_pass(ops, snapshot, opts)
    end
  end

  def validate(_other, _snapshot, _opts),
    do: {:error, {:invalid_patch, [:bad_patch_shape]}}

  @spec fingerprint(snapshot(), map() | [map()]) :: String.t()
  def fingerprint(snapshot, patch)

  def fingerprint(snapshot, %{"ops" => ops}), do: fingerprint(snapshot, ops)

  def fingerprint(snapshot, ops) do
    case touched_ids(ops) do
      :global -> hash_terms(global_terms(snapshot))
      ids -> hash_terms(Enum.map(ids, &touched_term(snapshot, &1)))
    end
  end

  @spec fingerprint(snapshot()) :: String.t()
  def fingerprint(snapshot), do: hash_terms(global_terms(snapshot))

  @spec touched_ids(map() | [map()]) :: [String.t()] | :global
  def touched_ids(%{"ops" => ops}), do: touched_ids(ops)

  def touched_ids(ops) when is_list(ops) do
    ops
    |> Enum.reduce_while(MapSet.new(), fn op, acc ->
      case op_touched_ids(op) do
        :global -> {:halt, :global}
        ids -> {:cont, Enum.into(ids, acc)}
      end
    end)
    |> case do
      :global -> :global
      set -> set |> MapSet.to_list() |> Enum.sort()
    end
  end

  def touched_ids(_other), do: :global

  defp op_touched_ids(%{"op" => "add_actor", "id" => id} = op) when is_binary(id) do
    seeded =
      case Map.get(op, "overrides", %{}) do
        %{"neighborhood" => nbs} when is_list(nbs) -> Enum.filter(nbs, &is_binary/1)
        _ -> []
      end

    [id | seeded]
  end

  defp op_touched_ids(%{"op" => "retire_actor", "id" => id} = op) when is_binary(id) do
    case Map.get(op, "superseded_by") do
      s when is_binary(s) -> [id, s]
      _ -> [id]
    end
  end

  defp op_touched_ids(%{"op" => name, "id" => id})
       when name in ~w(admit_actor restore_actor set_agency) and is_binary(id),
       do: [id]

  defp op_touched_ids(%{"op" => "rewire_neighborhood"} = op) do
    adds = Map.get(op, "add", [])
    removes = Map.get(op, "remove", [])

    if is_list(adds) and is_list(removes) do
      (adds ++ removes)
      |> Enum.flat_map(fn
        [a, b] when is_binary(a) and is_binary(b) -> [a, b]
        _ -> []
      end)
    else
      :global
    end
  end

  defp op_touched_ids(%{"op" => "bulk_rewire"}), do: :global

  defp op_touched_ids(_op), do: :global

  defp global_terms(snapshot) do
    snapshot
    |> Enum.map(fn {id, node} -> node_term(id, node) end)
    |> Enum.sort()
  end

  defp touched_term(snapshot, id) do
    case Map.get(snapshot, id) do
      nil -> {id, :absent}
      node -> node_term(id, node)
    end
  end

  defp node_term(id, node) do
    {id, Map.get(node, :status, "active"),
     node |> Map.get(:neighborhood, MapSet.new()) |> Enum.sort()}
  end

  defp hash_terms(terms) do
    :crypto.hash(:sha256, :erlang.term_to_binary(terms))
    |> Base.encode16(case: :lower)
  end

  @spec apply_ops(snapshot(), [map()]) :: snapshot()
  def apply_ops(snapshot, ops), do: Enum.reduce(ops, snapshot, &apply_op/2)

  defp shape_pass(ops, max_ops, opts) do
    count_errors =
      cond do
        ops == [] -> [:empty_ops]
        length(ops) > max_ops -> [{:too_many_ops, length(ops), max_ops}]
        true -> []
      end

    op_errors =
      ops |> Enum.with_index() |> Enum.flat_map(fn {op, i} -> op_shape_errors(op, i) end)

    count_errors ++ op_errors ++ cross_op_errors(ops) ++ erase_authority_errors(ops, opts)
  end

  defp op_shape_errors(%{"op" => name} = op, i) when name in @known_ops do
    case name do
      "add_actor" -> add_actor_shape(op, i)
      "admit_actor" -> id_shape(op, i)
      "set_agency" -> set_agency_shape(op, i)
      "retire_actor" -> retire_shape(op, i)
      "restore_actor" -> id_shape(op, i)
      "rewire_neighborhood" -> rewire_shape(op, i)
      "bulk_rewire" -> bulk_rewire_shape(op, i)
    end
  end

  defp op_shape_errors(%{"op" => name}, i), do: [{:unknown_op, name, i}]
  defp op_shape_errors(_other, i), do: [{:bad_shape, i}]

  defp add_actor_shape(op, i) do
    id_errs = id_shape(op, i)

    from_errs =
      case op["from"] do
        %{"kind" => "branch", "actor" => a, "branch" => b} when is_binary(a) and is_binary(b) ->
          []

        %{"kind" => "template", "actor" => a} when is_binary(a) ->
          []

        _ ->
          [{:bad_from, i}]
      end

    override_errs =
      case Map.get(op, "overrides", %{}) do
        m when is_map(m) ->
          m
          |> Map.keys()
          |> Enum.reject(&override_allowed?/1)
          |> Enum.map(&{:override_not_allowed, &1, i})

        _ ->
          [{:bad_overrides, i}]
      end

    id_errs ++ from_errs ++ override_errs
  end

  defp retire_shape(op, i) do
    mode = Map.get(op, "mode", "ossify")

    mode_errs = if mode in @retire_modes, do: [], else: [{:bad_retire_mode, mode, i}]

    successor_errs =
      case {mode, op["superseded_by"]} do
        {"supersede", s} when is_binary(s) ->
          cond do
            not Regex.match?(@actor_id_re, s) -> [{:bad_successor, s, i}]
            s == op["id"] -> [{:self_supersede, s, i}]
            true -> []
          end

        {"supersede", _} ->
          [{:missing_successor, i}]

        _ ->
          []
      end

    reason_errs =
      case {mode, op["reason"]} do
        {"erase", r} when is_binary(r) ->
          if r in @erase_reasons, do: [], else: [{:bad_erase_reason, r, i}]

        {"erase", _} ->
          [{:erase_reason_required, i}]

        _ ->
          []
      end

    id_shape(op, i) ++ mode_errs ++ successor_errs ++ reason_errs ++ ack_shape(op, mode, i)
  end

  defp ack_shape(op, mode, i) do
    case {mode, Map.get(op, "acknowledged_by")} do
      {_, nil} ->
        []

      {m, _ack} when m != "ossify" ->
        [{:ack_not_applicable, m, i}]

      {"ossify", %{"actor" => actor, "role" => role} = ack}
      when is_binary(actor) and is_binary(role) ->
        actor_errs = if String.trim(actor) == "", do: [{:bad_ack_actor, i}], else: []
        role_errs = if role in @ack_roles, do: [], else: [{:bad_ack_role, role, i}]

        evidence_errs =
          case {role, Map.get(ack, "evidence")} do
            {"orchestrator", e} when is_binary(e) ->
              if String.trim(e) == "", do: [{:ack_evidence_required, i}], else: []

            {"orchestrator", _} ->
              [{:ack_evidence_required, i}]

            _ ->
              []
          end

        actor_errs ++ role_errs ++ evidence_errs

      {"ossify", _malformed} ->
        [{:bad_ack, i}]
    end
  end

  defp set_agency_shape(op, i) do
    level_errs =
      case Map.get(op, "level") do
        l when is_integer(l) and l >= 0 and l <= @max_agency_level -> []
        l -> [{:bad_agency_level, l, i}]
      end

    id_shape(op, i) ++ level_errs
  end

  defp id_shape(op, i) do
    case op["id"] do
      id when is_binary(id) ->
        if Regex.match?(@actor_id_re, id), do: [], else: [{:bad_actor_id, id, i}]

      _ ->
        [{:missing_id, i}]
    end
  end

  defp rewire_shape(op, i) do
    adds = Map.get(op, "add", [])
    removes = Map.get(op, "remove", [])

    cond do
      not (is_list(adds) and is_list(removes)) ->
        [{:bad_shape, i}]

      adds == [] and removes == [] ->
        [{:empty_rewire, i}]

      true ->
        Enum.flat_map(adds ++ removes, fn
          [a, b] when is_binary(a) and is_binary(b) and a != b -> []
          [a, a] -> [{:self_edge, a, i}]
          e -> [{:bad_edge, e, i}]
        end)
    end
  end

  defp bulk_rewire_shape(op, i) do
    target_errs =
      case op["target"] do
        t when is_binary(t) ->
          if Regex.match?(@actor_id_re, t), do: [], else: [{:bad_actor_id, t, i}]

        _ ->
          [{:missing_target, i}]
      end

    redirect_errs =
      case Map.get(op, "redirect_to") do
        nil ->
          []

        r when is_binary(r) ->
          cond do
            not Regex.match?(@actor_id_re, r) -> [{:bad_redirect_to, r, i}]
            r == op["target"] -> [{:self_redirect, r, i}]
            true -> []
          end

        r ->
          [{:bad_redirect_to, r, i}]
      end

    target_errs ++ redirect_errs ++ scope_shape(Map.get(op, "scope"), i)
  end

  defp scope_shape(%{"kind" => kind} = scope, i) when kind in @scope_kinds,
    do: supported_scope_shape(scope, i)

  defp scope_shape(%{"kind" => kind}, i) when kind in @future_scope_kinds,
    do: [{:scope_kind_not_yet_supported, kind, i}]

  defp scope_shape(scope, i), do: [{:bad_scope, scope, i}]

  defp supported_scope_shape(%{"kind" => "actors", "ids" => ids}, i) when is_list(ids) do
    if ids == [] do
      [{:empty_scope, i}]
    else
      ids
      |> Enum.reject(&(is_binary(&1) and Regex.match?(@actor_id_re, &1)))
      |> Enum.map(&{:bad_actor_id, &1, i})
    end
  end

  defp supported_scope_shape(%{"kind" => "actors"}, i), do: [{:missing_scope_ids, i}]
  defp supported_scope_shape(%{"kind" => "neighbors"}, _i), do: []

  @spec resolve_scope(map(), String.t(), (String.t() -> [String.t()])) ::
          {:ok, [String.t()]} | {:error, term()}
  def resolve_scope(scope, target, neighbors_fun)

  def resolve_scope(%{"kind" => "actors", "ids" => ids}, target, _neighbors_fun)
      when is_list(ids) do
    {:ok, ids |> Enum.uniq() |> List.delete(target)}
  end

  def resolve_scope(%{"kind" => "neighbors"}, target, neighbors_fun) do
    {:ok, target |> neighbors_fun.() |> Enum.uniq() |> List.delete(target)}
  end

  def resolve_scope(%{"kind" => kind}, _target, _neighbors_fun)
      when kind in @future_scope_kinds do
    {:error, {:scope_kind_not_yet_supported, kind}}
  end

  def resolve_scope(scope, _target, _neighbors_fun), do: {:error, {:bad_scope, scope}}

  defp erase_authority_errors(ops, opts) do
    erases =
      Enum.filter(ops, &(is_map(&1) and &1["op"] == "retire_actor" and &1["mode"] == "erase"))

    if erases == [] do
      []
    else
      proposer = Keyword.get(opts, :proposer)

      if Enum.all?(erases, &erase_authorized?(proposer, &1, opts)) do
        []
      else
        [{:erase_not_authorized, proposer}]
      end
    end
  end

  defp erase_authorized?(proposer, op, opts) do
    check = Keyword.get(opts, :mandate_check, &default_mandate_check/3)
    check.("graph_patch:erase", %{"actor" => op["actor"] || op["id"]}, proposer)
  end

  defp default_mandate_check(action, instance, proposer) do
    match?(
      {:ok, _},
      Crane.Mandate.Gate.require(action, instance, proposer,
        record: true,
        context: %{op: "retire_actor", mode: "erase"}
      )
    )
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp override_allowed?(field) do
    rule = PermissionTable.rule_for(field)
    rule.tier not in [:t0, :t1] and rule.self_proposal != :blocked
  end

  defp cross_op_errors(ops) do
    retire_restore_conflicts =
      MapSet.intersection(ids_for(ops, "retire_actor"), ids_for(ops, "restore_actor"))
      |> Enum.map(&{:retire_restore_conflict, &1})

    admit_retire_conflicts =
      MapSet.intersection(ids_for(ops, "admit_actor"), ids_for(ops, "retire_actor"))
      |> Enum.map(&{:admit_retire_conflict, &1})

    agency_conflicts =
      ids_for(ops, "set_agency")
      |> MapSet.intersection(
        MapSet.union(ids_for(ops, "admit_actor"), ids_for(ops, "retire_actor"))
      )
      |> Enum.map(&{:agency_op_conflict, &1})

    edge_add_remove_conflicts(ops) ++
      retire_restore_conflicts ++ admit_retire_conflicts ++ agency_conflicts
  end

  defp ids_for(ops, name) do
    for %{"op" => ^name, "id" => id} when is_binary(id) <- ops, into: MapSet.new(), do: id
  end

  defp edge_add_remove_conflicts(ops) do
    {adds, removes} =
      Enum.reduce(ops, {MapSet.new(), MapSet.new()}, fn
        %{"op" => "rewire_neighborhood"} = op, {as, rs} ->
          {collect_edges(op, "add", as), collect_edges(op, "remove", rs)}

        _op, acc ->
          acc
      end)

    MapSet.intersection(adds, removes)
    |> Enum.map(&{:edge_add_remove_conflict, MapSet.to_list(&1)})
  end

  defp collect_edges(op, key, set) do
    op
    |> Map.get(key, [])
    |> Enum.reduce(set, fn
      [a, b], acc when is_binary(a) and is_binary(b) -> MapSet.put(acc, MapSet.new([a, b]))
      _, acc -> acc
    end)
  end

  defp apply_pass(ops, snapshot, opts) do
    ctx = %{
      artifact_exists?: Keyword.get(opts, :artifact_exists?, fn _from -> true end),
      agency_tally: Keyword.get(opts, :agency_tally, fn _id -> 0 end),
      quorum_waiver: Keyword.get(opts, :quorum_waiver, fn _proposer, _id, _level -> false end),
      proposer: Keyword.get(opts, :proposer)
    }

    {final, errors, warnings, summary, retire_infos} =
      Enum.reduce(ops, {snapshot, [], [], [], []}, fn op, {graph, errs, warns, summ, infos} ->
        case check_and_apply(op, graph, ctx) do
          {:ok, graph2, new_warns, effect} ->
            infos2 =
              if op["op"] == "retire_actor" do
                infos ++
                  [
                    %{
                      id: op["id"],
                      mode: Map.get(op, "mode", "ossify"),
                      ack: Map.get(op, "acknowledge_capability_loss", false),
                      acknowledged_by: Map.get(op, "acknowledged_by")
                    }
                  ]
              else
                infos
              end

            {graph2, errs, warns ++ new_warns, summ ++ [effect], infos2}

          {:error, new_errs} ->
            {graph, errs ++ new_errs, warns, summ, infos}
        end
      end)

    {end_errors, end_warnings} = end_state_checks(final, snapshot, retire_infos, opts)

    case errors ++ end_errors do
      [] -> {:ok, %{summary: summary, warnings: warnings ++ end_warnings, result: final}}
      all -> {:error, {:invalid_patch, all}}
    end
  end

  defp check_and_apply(%{"op" => "add_actor", "id" => id} = op, graph, ctx) do
    cond do
      Map.has_key?(graph, id) ->
        {:error, [{:actor_exists, id}]}

      not ctx.artifact_exists?.(op["from"]) ->
        {:error, [{:from_artifact_missing, op["from"]}]}

      true ->
        overrides = Map.get(op, "overrides", %{})
        neighbors = Map.get(overrides, "neighborhood", [])

        case Enum.flat_map(neighbors, &endpoint_errors(graph, &1)) do
          [] ->
            {:ok, apply_op(op, graph), [],
             %{
               "op" => "add_actor",
               "id" => id,
               "effect" => "adds node #{id} with #{length(neighbors)} symmetric edge(s)"
             }}

          errs ->
            {:error, errs}
        end
    end
  end

  defp check_and_apply(%{"op" => "retire_actor", "id" => id} = op, graph, _ctx) do
    mode = Map.get(op, "mode", "ossify")
    node = graph[id]
    successor = op["superseded_by"]

    cond do
      node == nil ->
        {:error, [{:unknown_actor, id}]}

      mode == "ossify" and Map.get(node, :status) == "ossified" ->
        {:error, [{:already_ossified, id}]}

      mode == "supersede" and graph[successor] == nil ->
        {:error, [{:unknown_successor, successor}]}

      mode == "supersede" and Map.get(graph[successor], :status) == "ossified" ->
        {:error, [{:ossified_successor, successor}]}

      true ->
        edge_count = node |> Map.get(:neighborhood, MapSet.new()) |> MapSet.size()
        {:ok, apply_op(op, graph), [], retire_effect(mode, id, op, edge_count)}
    end
  end

  defp check_and_apply(%{"op" => "admit_actor", "id" => id} = op, graph, _ctx) do
    node = graph[id]

    cond do
      node == nil ->
        {:error, [{:unknown_actor, id}]}

      Map.get(node, :status) != "shadow" ->
        {:error, [{:not_shadow, id, Map.get(node, :status)}]}

      true ->
        caps = Map.get(node, :capabilities, [])

        {unstaffed, shared} =
          Enum.split_with(caps, fn cap ->
            not Enum.any?(graph, fn {other_id, other} ->
              other_id != id and Map.get(other, :status) in ["active", "idle"] and
                cap in Map.get(other, :capabilities, [])
            end)
          end)

        warnings = Enum.map(shared, &{:admits_shared_capability, id, &1})

        {:ok, apply_op(op, graph), warnings,
         %{
           "op" => "admit_actor",
           "id" => id,
           "capabilities" => caps,
           "staffs" => unstaffed,
           "effect" =>
             "admits #{id}: shadow → active, routable for #{length(caps)} capabilit#{if length(caps) == 1, do: "y", else: "ies"}" <>
               case {unstaffed, shared} do
                 {[], []} ->
                   " (declares none)"

                 {u, []} ->
                   " — staffs #{Enum.join(u, ", ")} (currently unstaffed)"

                 {[], s} ->
                   " — joins existing holders of #{Enum.join(s, ", ")}"

                 {u, s} ->
                   " — staffs #{Enum.join(u, ", ")} (currently unstaffed); joins holders of #{Enum.join(s, ", ")}"
               end
         }}
    end
  end

  defp check_and_apply(%{"op" => "set_agency", "id" => id, "level" => level} = op, graph, ctx) do
    node = graph[id]
    current = node && Map.get(node, :agency_level, 0)
    tally = ctx.agency_tally.(id)
    waived = level > tally and ctx.quorum_waiver.(ctx.proposer, id, level) == true

    cond do
      node == nil ->
        {:error, [{:unknown_actor, id}]}

      level != tally and not waived ->
        {:error, [{:agency_not_tallied, id, level, tally}]}

      level == current ->
        {:error, [{:agency_unchanged, id, level}]}

      level < current ->
        {:error, [{:agency_not_raised, id, current, level}]}

      true ->
        becomes_routable = current == 0 and is_nil(Map.get(node, :module))

        {:ok, apply_op(op, graph), [],
         %{
           "op" => "set_agency",
           "id" => id,
           "from" => current,
           "to" => level,
           "tally" => tally,
           "waived" => waived,
           "becomes_routable" => becomes_routable,
           "effect" =>
             "raises #{id} agency_level #{current} → #{level} " <>
               if(waived,
                 do:
                   "(peer tally: #{tally} — QUORUM WAIVED by #{ctx.proposer} under agency_quorum:waive standing)",
                 else: "(peer tally: #{tally})"
               ) <>
               if(becomes_routable,
                 do: " — becomes dispatchable as an agent (was registered but unreachable)",
                 else: ""
               )
         }}
    end
  end

  defp check_and_apply(%{"op" => "restore_actor", "id" => id} = op, graph, _ctx) do
    node = graph[id]

    cond do
      node == nil ->
        {:error, [{:unknown_actor, id}]}

      Map.get(node, :status) != "ossified" ->
        {:error, [{:not_ossified, id}]}

      true ->
        prior = Map.get(node, :prior_status) || "active"

        {:ok, apply_op(op, graph), [],
         %{
           "op" => "restore_actor",
           "id" => id,
           "effect" =>
             "restores #{id} to status #{prior} (edges NOT resurrected — " <>
               "EDS re-bonds organically, or pair with rewire ops)"
         }}
    end
  end

  defp check_and_apply(%{"op" => "rewire_neighborhood"} = op, graph, _ctx) do
    adds = Map.get(op, "add", [])
    removes = Map.get(op, "remove", [])

    endpoint_errs =
      Enum.flat_map(List.flatten(adds) |> Enum.uniq(), &endpoint_errors(graph, &1)) ++
        Enum.flat_map(List.flatten(removes) |> Enum.uniq(), &existence_errors(graph, &1))

    if endpoint_errs != [] do
      {:error, endpoint_errs}
    else
      warns =
        Enum.flat_map(adds, fn [a, b] ->
          if edge?(graph, a, b), do: [{:edge_exists, [a, b]}], else: []
        end) ++
          Enum.flat_map(removes, fn [a, b] ->
            if edge?(graph, a, b), do: [], else: [{:edge_absent, [a, b]}]
          end)

      {:ok, apply_op(op, graph), warns,
       %{
         "op" => "rewire_neighborhood",
         "effect" => "adds #{length(adds)} edge(s), removes #{length(removes)} edge(s)"
       }}
    end
  end

  defp check_and_apply(%{"op" => "bulk_rewire", "target" => target} = op, graph, _ctx) do
    redirect = Map.get(op, "redirect_to")

    with [] <- existence_errors(graph, target),
         [] <- if(redirect, do: endpoint_errors(graph, redirect), else: []),
         {:ok, sources} <- resolve_scope(op["scope"], target, &snapshot_neighbors(graph, &1)) do
      source_errs = Enum.flat_map(sources, &existence_errors(graph, &1))
      redirect_errs = if redirect, do: bulk_redirect_errors(sources, redirect), else: []

      cond do
        source_errs ++ redirect_errs != [] ->
          {:error, source_errs ++ redirect_errs}

        true ->
          warns =
            sources
            |> Enum.reject(&edge?(graph, &1, target))
            |> Enum.map(&{:edge_absent, [&1, target]})

          {:ok, apply_op(op, graph), warns,
           %{
             "op" => "bulk_rewire",
             "target" => target,
             "scope_kind" => Map.get(op["scope"] || %{}, "kind"),
             "resolved" => sources,
             "effect" =>
               "#{length(sources)} actor(s) stop referencing #{target}" <>
                 if(redirect, do: ", redirected to #{redirect}", else: "")
           }}
      end
    else
      {:error, reason} -> {:error, [reason]}
      errs when is_list(errs) -> {:error, errs}
    end
  end

  defp bulk_redirect_errors(sources, redirect) do
    if redirect in sources, do: [{:self_edge, redirect}], else: []
  end

  defp snapshot_neighbors(graph, id) do
    graph |> Map.get(id, %{}) |> Map.get(:neighborhood, MapSet.new()) |> Enum.to_list()
  end

  defp retire_effect("ossify", id, op, edge_count) do
    base = %{
      "op" => "retire_actor",
      "mode" => "ossify",
      "id" => id,
      "effect" =>
        "ossifies #{id} (state preserved in place, restorable), severing #{edge_count} edge(s)"
    }

    case Map.get(op, "acknowledged_by") do
      %{} = ack -> Map.put(base, "acknowledged_by", ack)
      _ -> base
    end
  end

  defp retire_effect("supersede", id, op, edge_count) do
    %{
      "op" => "retire_actor",
      "mode" => "supersede",
      "id" => id,
      "superseded_by" => op["superseded_by"],
      "effect" =>
        "supersedes #{id} into #{op["superseded_by"]} (capabilities + #{edge_count} edge(s) " <>
          "inherited and reconciled), then removes #{id}"
    }
  end

  defp retire_effect("erase", id, op, edge_count) do
    %{
      "op" => "retire_actor",
      "mode" => "erase",
      "id" => id,
      "reason" => op["reason"],
      "effect" =>
        "ERASES #{id} (reason: #{op["reason"]}, irreversible), severing #{edge_count} edge(s)"
    }
  end

  defp endpoint_errors(graph, id) do
    case graph[id] do
      nil -> [{:unknown_actor, id}]
      %{status: "ossified"} -> [{:ossified_endpoint, id}]
      _ -> []
    end
  end

  defp existence_errors(graph, id) do
    if Map.has_key?(graph, id), do: [], else: [{:unknown_actor, id}]
  end

  defp end_state_checks(final, original, retire_infos, opts) do
    fraction =
      Keyword.get(
        opts,
        :max_retire_fraction,
        Application.get_env(:crane, :graph_patch_max_retire_fraction, 0.2)
      )

    alive_after = final |> Enum.count(fn {_id, n} -> alive_node?(n) end)
    allowed_retires = max(1, floor(fraction * map_size(original)))
    retire_count = length(retire_infos)

    empty = if alive_after == 0, do: [:graph_empty], else: []

    blast =
      if retire_count > allowed_retires,
        do: [{:retire_blast_radius, retire_count, allowed_retires}],
        else: []

    {cap_errors, cap_warnings} = capability_checks(final, original, retire_infos, opts)

    {empty ++ blast ++ cap_errors, cap_warnings}
  end

  defp capability_checks(final, original, retire_infos, opts) do
    alive_caps =
      final
      |> Enum.filter(fn {_id, n} -> alive_node?(n) end)
      |> Enum.flat_map(fn {_id, n} -> Map.get(n, :capabilities, []) end)
      |> MapSet.new()

    Enum.reduce(retire_infos, {[], []}, fn %{id: id, mode: mode, ack: ack} = info,
                                           {errs, warns} ->
      caps = original |> Map.get(id, %{}) |> Map.get(:capabilities, [])
      lost = Enum.reject(caps, &MapSet.member?(alive_caps, &1))

      cond do
        lost == [] ->
          {errs, warns}

        mode == "ossify" ->
          case ossify_ack_check(Map.get(info, :acknowledged_by), id, lost, original, opts) do
            :ok -> {errs, warns ++ [{:capability_dormant, id, lost}]}
            {:error, err} -> {errs ++ [err], warns}
          end

        ack ->
          {errs, warns}

        true ->
          {errs ++ [{:capability_loss, id, lost}], warns}
      end
    end)
  end

  defp ossify_ack_check(nil, id, lost, _original, _opts),
    do: {:error, {:capability_loss_unacknowledged, id, lost}}

  defp ossify_ack_check(%{"actor" => actor, "role" => "orchestrator"}, id, _lost, _original, opts) do
    authorities =
      Keyword.get(
        opts,
        :ossify_ack_authorities,
        Application.get_env(:crane, :graph_patch_ossify_ack_authorities, [
          "orchestrator:engine",
          "operator",
          "engineer"
        ])
      )

    if actor in authorities, do: :ok, else: {:error, {:ack_not_authorized, actor, id}}
  end

  defp ossify_ack_check(%{"actor" => actor, "role" => "neighborhood"}, id, _lost, original, _opts) do
    neighbors = original |> Map.get(id, %{}) |> Map.get(:neighborhood, MapSet.new())

    if MapSet.member?(neighbors, actor),
      do: :ok,
      else: {:error, {:ack_not_neighbor, actor, id}}
  end

  defp apply_op(%{"op" => "add_actor", "id" => id} = op, graph) do
    overrides = Map.get(op, "overrides", %{})
    neighbors = Map.get(overrides, "neighborhood", [])

    node = %{
      status: Map.get(overrides, "status", "active"),
      capabilities: Map.get(overrides, "capabilities", []),
      neighborhood: MapSet.new(neighbors)
    }

    graph
    |> Map.put(id, node)
    |> then(fn g ->
      Enum.reduce(neighbors, g, fn nb, acc ->
        Map.update(
          acc,
          nb,
          %{status: "active", capabilities: [], neighborhood: MapSet.new([id])},
          fn n ->
            Map.update(n, :neighborhood, MapSet.new([id]), &MapSet.put(&1, id))
          end
        )
      end)
    end)
  end

  defp apply_op(%{"op" => "retire_actor", "id" => id} = op, graph) do
    case Map.get(op, "mode", "ossify") do
      "ossify" -> ossify(graph, id)
      "supersede" -> supersede(graph, id, op["superseded_by"])
      "erase" -> erase(graph, id)
    end
  end

  defp apply_op(%{"op" => "admit_actor", "id" => id}, graph) do
    Map.update!(graph, id, &Map.put(&1, :status, "active"))
  end

  defp apply_op(%{"op" => "set_agency", "id" => id, "level" => level}, graph) do
    Map.update!(graph, id, &Map.put(&1, :agency_level, level))
  end

  defp apply_op(%{"op" => "restore_actor", "id" => id}, graph) do
    Map.update!(graph, id, fn n ->
      n
      |> Map.put(:status, Map.get(n, :prior_status) || "active")
      |> Map.delete(:prior_status)
    end)
  end

  defp apply_op(%{"op" => "rewire_neighborhood"} = op, graph) do
    graph2 =
      Enum.reduce(Map.get(op, "add", []), graph, fn [a, b], acc ->
        acc |> put_edge(a, b) |> put_edge(b, a)
      end)

    Enum.reduce(Map.get(op, "remove", []), graph2, fn [a, b], acc ->
      acc |> drop_edge(a, b) |> drop_edge(b, a)
    end)
  end

  defp apply_op(%{"op" => "bulk_rewire", "target" => target} = op, graph) do
    redirect = Map.get(op, "redirect_to")

    case resolve_scope(op["scope"], target, &snapshot_neighbors(graph, &1)) do
      {:ok, sources} ->
        Enum.reduce(sources, graph, fn s, acc ->
          acc = acc |> drop_edge(s, target) |> drop_edge(target, s)

          if redirect, do: acc |> put_edge(s, redirect) |> put_edge(redirect, s), else: acc
        end)

      {:error, _} ->
        graph
    end
  end

  defp ossify(graph, id) do
    Map.update!(graph, id, fn n ->
      n
      |> Map.put(:prior_status, Map.get(n, :status, "active"))
      |> Map.put(:status, "ossified")
      |> Map.put(:neighborhood, MapSet.new())
    end)
  end

  defp supersede(graph, id, successor) do
    node = graph[id]
    former = node |> Map.get(:neighborhood, MapSet.new())
    inherited_edges = former |> MapSet.delete(successor) |> MapSet.delete(id)

    graph
    |> erase(id)
    |> Map.update!(successor, fn s ->
      s
      |> Map.update(:capabilities, [], fn caps ->
        Enum.uniq(caps ++ Map.get(node, :capabilities, []))
      end)
      |> Map.update(:neighborhood, inherited_edges, &MapSet.union(&1, inherited_edges))
    end)
    |> then(fn g ->
      Enum.reduce(inherited_edges, g, fn nb, acc -> put_edge(acc, nb, successor) end)
    end)
  end

  defp erase(graph, id) do
    former = graph[id] |> Map.get(:neighborhood, MapSet.new())

    graph
    |> Map.delete(id)
    |> sever_from_neighbors(id, former)
  end

  defp sever_from_neighbors(graph, id, former) do
    Enum.reduce(former, graph, fn nb, acc ->
      Map.update(acc, nb, %{}, fn n ->
        Map.update(n, :neighborhood, MapSet.new(), &MapSet.delete(&1, id))
      end)
    end)
  end

  defp put_edge(graph, a, b),
    do:
      Map.update!(graph, a, fn n ->
        Map.update(n, :neighborhood, MapSet.new([b]), &MapSet.put(&1, b))
      end)

  defp drop_edge(graph, a, b),
    do:
      Map.update!(graph, a, fn n ->
        Map.update(n, :neighborhood, MapSet.new(), &MapSet.delete(&1, b))
      end)

  defp edge?(graph, a, b) do
    case graph[a] do
      nil -> false
      n -> n |> Map.get(:neighborhood, MapSet.new()) |> MapSet.member?(b)
    end
  end

  defp alive_node?(n), do: Map.get(n, :status) != "ossified"
end
