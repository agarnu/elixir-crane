# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Scope do
  @moduledoc """
  This module defines the scope an audit applies to: the whole actor directory, a plane, or
  the connected graph component around an anchor actor. It parses and describes scope values
  written as tuples, strings, or maps.

  It resolves a scope to its member actor ids and keeps only voters, meaning actors whose
  status is not shadow, spawning, or ossified and whose agency level is at least 1. It
  computes the signatory quorum as the larger of a configured minimum and one third of the
  member count, rounded up. It also reports whether a scope has enough voters to meet that
  quorum. Lookup failures are recorded through FailSoft and yield an empty member list.

  - parse/1 normalizes a scope from atoms, tuples, strings, or maps
  - members/1 returns the sorted, deduplicated voter ids for a scope
  - required_signatories/1 computes the quorum size for a scope or member count
  - callable?/1 checks whether a scope has enough voters to meet quorum
  - min_signatories/0 reads the :auditor_min_signatories config key, defaulting to 7
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Planes

  @type t :: :global | {:plane, String.t()} | {:graph, String.t()}

  @default_min_signatories 7
  @inactive ~w(shadow spawning ossified)

  @spec parse(term()) :: {:ok, t()} | {:error, :bad_scope}
  def parse(:global), do: {:ok, :global}
  def parse("global"), do: {:ok, :global}
  def parse({:plane, id}) when is_binary(id) and id != "", do: {:ok, {:plane, id}}
  def parse({:graph, id}) when is_binary(id) and id != "", do: {:ok, {:graph, id}}
  def parse("plane:" <> id) when id != "", do: {:ok, {:plane, id}}
  def parse("graph:" <> id) when id != "", do: {:ok, {:graph, id}}
  def parse(%{"kind" => "global"}), do: {:ok, :global}
  def parse(%{"kind" => "plane", "id" => id}) when is_binary(id), do: {:ok, {:plane, id}}
  def parse(%{"kind" => "graph", "id" => id}) when is_binary(id), do: {:ok, {:graph, id}}
  def parse(_), do: {:error, :bad_scope}

  @spec describe(t()) :: String.t()
  def describe(:global), do: "global"
  def describe({:plane, id}), do: "plane:" <> id
  def describe({:graph, id}), do: "graph:" <> id

  @spec to_map(t()) :: map()
  def to_map(:global), do: %{"kind" => "global"}
  def to_map({:plane, id}), do: %{"kind" => "plane", "id" => id}
  def to_map({:graph, id}), do: %{"kind" => "graph", "id" => id}

  @spec level(t()) :: atom()
  def level(:global), do: :global
  def level({:plane, _}), do: :plane
  def level({:graph, _}), do: :graph

  @spec members(t()) :: [String.t()]
  def members(scope) do
    scope
    |> raw_members()
    |> Enum.filter(&voter?/1)
    |> Enum.uniq()
    |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("scope.members", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("scope.members", {:exit, reason})
      []
  end

  @spec raw_members(t()) :: [String.t()]
  def raw_members(:global) do
    EDS.directory_entries() |> Enum.map(fn {id, _soul} -> id end)
  end

  def raw_members({:plane, id}), do: Planes.member_ids_of(id)

  def raw_members({:graph, anchor}) do
    topology = EDS.neighborhood_topology()

    undirected =
      Enum.reduce(topology, %{}, fn {id, neighbors}, acc ->
        Enum.reduce(List.wrap(neighbors), Map.update(acc, id, MapSet.new(), & &1), fn n, acc2 ->
          n = to_string(n)

          acc2
          |> Map.update(id, MapSet.new([n]), &MapSet.put(&1, n))
          |> Map.update(n, MapSet.new([id]), &MapSet.put(&1, id))
        end)
      end)

    component(undirected, [anchor], MapSet.new([anchor])) |> MapSet.to_list()
  end

  defp component(_graph, [], seen), do: seen

  defp component(graph, [node | rest], seen) do
    next =
      graph
      |> Map.get(node, MapSet.new())
      |> Enum.reject(&MapSet.member?(seen, &1))

    component(graph, rest ++ next, Enum.reduce(next, seen, &MapSet.put(&2, &1)))
  end

  @spec required_signatories(t() | non_neg_integer()) :: pos_integer()
  def required_signatories(n) when is_integer(n) and n >= 0,
    do: max(min_signatories(), ceil_third(n))

  def required_signatories(scope), do: scope |> members() |> length() |> required_signatories()

  @spec callable?(t()) :: boolean()
  def callable?(scope) do
    n = scope |> members() |> length()
    n >= required_signatories(n)
  end

  def min_signatories,
    do: Application.get_env(:crane, :auditor_min_signatories, @default_min_signatories)

  defp ceil_third(n), do: div(n + 2, 3)

  @spec voter?(String.t()) :: boolean()
  def voter?(actor_id) when is_binary(actor_id) do
    case EDS.get_soul(actor_id) do
      soul when is_map(soul) ->
        status = to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")
        agency = Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0
        status not in @inactive and is_integer(agency) and agency >= 1

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def voter?(_), do: false
end
