# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PlaneResolver do
  @moduledoc """
  Chooses which active plane applies to a given context and computes the overlay that plane
  inherits from its ancestors. Each plane's bindings are scored by match type: a dag_fragment
  matching both the initiative and sub-goal scores 4, an initiative match scores 3, a
  capability match scores 2, and an actor match scores 1. The highest-scoring plane wins, and
  a tie at the top score is reported as ambiguous rather than resolved. Errors during
  resolution return no match, and errors while walking the lineage fall back to the plane's
  own overlay. The module also lists the roles an actor holds within a given initiative.
  - resolve/1 returns the single most specific active plane for a context, :none, or
    {:ambiguous, ids}.
  - planes_for_actor/1 returns the ids of planes that resolve for an actor.
  - effective_overlay/1 merges overlays from a plane up its parent chain, capped at four
    levels and guarded against cycles.
  - role_context/3 returns an actor's roles filtered to one initiative.
  """

  require Logger

  alias Crane.{ActorRole, ExpertiseDirectoryServer, Plane, Planes}
  @max_lineage_depth 4

  @type resolution ::
          {:ok, %{plane: Plane.t(), binding: map(), specificity: pos_integer()}}
          | :none
          | {:ambiguous, [String.t()]}

  @spec resolve(map()) :: resolution()
  def resolve(ctx) when is_map(ctx) do
    candidates =
      Planes.list_by_status(:active)
      |> Enum.flat_map(fn plane ->
        case best_match(plane, ctx) do
          nil -> []
          {specificity, binding} -> [{specificity, plane, binding}]
        end
      end)

    case candidates do
      [] ->
        :none

      _some ->
        {top_specificity, _, _} = Enum.max_by(candidates, fn {s, _, _} -> s end)
        top = Enum.filter(candidates, fn {s, _, _} -> s == top_specificity end)

        case top do
          [{specificity, plane, binding}] ->
            {:ok, %{plane: plane, binding: binding, specificity: specificity}}

          several ->
            ids = several |> Enum.map(fn {_, plane, _} -> plane.id end) |> Enum.sort()

            Logger.warning(
              "[plane_resolver] refusing ambiguous resolution (specificity #{top_specificity}) " <>
                "between #{inspect(ids)} for #{inspect(Map.take(ctx, [:initiative, :sub_goal]))}"
            )

            {:ambiguous, ids}
        end
    end
  rescue
    _ -> :none
  end

  @spec planes_for_actor(String.t()) :: [String.t()]
  def planes_for_actor(actor_id) when is_binary(actor_id) do
    case resolve(%{actor: actor_id}) do
      {:ok, %{plane: plane}} -> [plane.id]
      {:ambiguous, ids} -> ids
      :none -> []
    end
  end

  def planes_for_actor(_actor_id), do: []

  @spec effective_overlay(Plane.t()) :: %{
          overlay: map(),
          lineage: [String.t()],
          truncated: boolean()
        }
  def effective_overlay(%Plane{} = plane) do
    {chain, truncated} = lineage_chain(plane, [plane], MapSet.new([plane.id]))
    ordered = Enum.reverse(chain)

    overlay =
      Enum.reduce(ordered, %{}, fn ancestor, acc ->
        merge_overlay(acc, ancestor.overlay)
      end)

    %{overlay: overlay, lineage: Enum.map(ordered, & &1.id), truncated: truncated}
  rescue
    _ -> %{overlay: plane.overlay, lineage: [plane.id], truncated: false}
  end

  @spec role_context(String.t(), String.t(), String.t() | nil) :: [map()]
  def role_context(actor_id, initiative_id, base_dir \\ nil)

  def role_context(actor_id, initiative_id, base_dir)
      when is_binary(actor_id) and is_binary(initiative_id) do
    base = base_dir || ExpertiseDirectoryServer.actors_root()

    ActorRole.list_roles(base, actor_id)
    |> Enum.filter(&(&1["initiative"] == initiative_id))
  rescue
    e ->
      Crane.FailSoft.record("plane_resolver.role_context", e)
      []
  end

  def role_context(_actor_id, _initiative_id, _base_dir), do: []

  defp best_match(%Plane{bindings: bindings}, ctx) do
    bindings
    |> Enum.flat_map(fn binding ->
      case binding_specificity(binding, ctx) do
        nil -> []
        specificity -> [{specificity, binding}]
      end
    end)
    |> case do
      [] -> nil
      matches -> Enum.max_by(matches, fn {s, _} -> s end)
    end
  end

  defp binding_specificity(%{"type" => "dag_fragment", "ref" => ref} = binding, ctx) do
    if ref == ctx[:initiative] and binding["fragment"] == ctx[:sub_goal] and
         is_binary(ctx[:sub_goal]),
       do: 4
  end

  defp binding_specificity(%{"type" => "initiative", "ref" => ref}, ctx) do
    if is_binary(ctx[:initiative]) and ref == ctx[:initiative], do: 3
  end

  defp binding_specificity(%{"type" => "capability", "ref" => ref}, ctx) do
    capability = ctx[:capability]

    capability =
      if is_atom(capability) and not is_nil(capability),
        do: to_string(capability),
        else: capability

    if is_binary(capability) and ref == capability, do: 2
  end

  defp binding_specificity(%{"type" => "actor", "ref" => ref}, ctx) do
    if is_binary(ctx[:actor]) and ref == ctx[:actor], do: 1
  end

  defp binding_specificity(_binding, _ctx), do: nil
  defp lineage_chain(%Plane{parent_id: nil}, chain, _seen), do: {chain, false}

  defp lineage_chain(%Plane{parent_id: parent_id}, chain, seen) do
    cond do
      length(chain) >= @max_lineage_depth ->
        {chain, true}

      MapSet.member?(seen, parent_id) ->
        Logger.warning("[plane_resolver] lineage cycle at #{parent_id} — truncating")
        {chain, true}

      true ->
        case Planes.get(parent_id) do
          nil -> {chain, true}
          parent -> lineage_chain(parent, chain ++ [parent], MapSet.put(seen, parent_id))
        end
    end
  end

  defp merge_overlay(base, child) do
    Map.merge(base, child, fn _key, base_scope, child_scope ->
      Map.merge(base_scope, child_scope, fn _scope, base_settings, child_settings ->
        Map.merge(base_settings, child_settings)
      end)
    end)
  end
end
