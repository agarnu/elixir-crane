# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Stakeholders do
  @moduledoc """
  Resolves the stakeholder roster for an action: the actors who should be consulted about it.
  Candidates come from ordered sources (plane members at the chosen level, capability experts
  from the expertise directory, then the holder's neighborhood), falling back to floor seats
  when none are found. Roles and performers are excluded, and only attested actors with an
  active status and agency level of at least 1 count as voters. Actors with running jobs are
  listed first in the roster.
  - resolve/1 builds the resolution map (roster, level, planes, sources, active_now).
  - member_ids/1 returns {:ok, roster} or {:error, reason} from a descriptor's stakeholders
    block.
  - descriptor_block/2 serializes a resolution and its spec into a string-keyed map.
  - bound_planes/3 returns sorted active plane ids bound to the given capabilities, plus an
    explicit plane id.
  - voter?/1 checks whether an actor id is attested, active, and has agency level 1 or higher.
  """

  alias Crane.Auditor.Scope
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Mandate.Standing
  alias Crane.Planes

  @levels [:plane, :graph, :global]
  @acting ~w(active idle)

  @type resolution :: %{
          roster: [String.t()],
          level: String.t(),
          action: String.t(),
          holder: String.t() | nil,
          planes: [String.t()],
          sources: %{String.t() => [String.t()]},
          active_now: [String.t()],
          performers: [String.t()]
        }

  @spec resolve(map()) :: resolution()
  def resolve(spec) when is_map(spec) do
    action = to_string(Map.get(spec, :action) || "")
    holder = normalize_holder(Map.get(spec, :holder))
    level = level_of(Map.get(spec, :level))

    tags =
      spec |> Map.get(:capabilities, []) |> List.wrap() |> Enum.map(&to_string/1) |> Enum.uniq()

    roles =
      spec
      |> Map.get(:roles, [])
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.uniq()
      |> List.delete(holder)

    floor =
      spec
      |> Map.get(:floor, [])
      |> List.wrap()
      |> Enum.map(&to_string/1)
      |> Enum.uniq()
      |> List.delete(holder)

    plane_id = Map.get(spec, :plane_id)

    performers =
      spec |> Map.get(:performers, []) |> List.wrap() |> Enum.map(&to_string/1) |> Enum.uniq()

    planes = bound_planes(tags, plane_id, level)

    rungs = [
      {"plane", fn -> level_members(level, planes, holder) end},
      {"capability", fn -> capability_members(tags, holder) end},
      {"neighborhood", fn -> neighborhood_members(holder) end}
    ]

    {members, sources} =
      Enum.reduce_while(rungs, {[], %{}}, fn {name, fun}, {_, acc} ->
        found = fun.() |> Enum.reject(&(&1 in roles or &1 in performers))

        case found do
          [] -> {:cont, {[], Map.put(acc, name, [])}}
          list -> {:halt, {list, Map.put(acc, name, list)}}
        end
      end)

    {members, sources} =
      case members do
        [] ->
          floor_seats = Enum.reject(floor, &(&1 in roles))
          {floor_seats, Map.put(sources, "floor", floor_seats)}

        list ->
          {list, sources}
      end

    active = if Map.get(spec, :active, true), do: active_actors(), else: []
    {first, rest} = Enum.split_with(members, &(&1 in active))
    ordered = first ++ rest

    %{
      roster: Enum.uniq(roles ++ ordered),
      level: to_string(level),
      action: action,
      holder: holder,
      planes: planes,
      sources: Map.put(sources, "role", roles),
      active_now: first,
      performers: performers
    }
  end

  @spec member_ids(map()) :: {:ok, [String.t()]} | {:error, term()}
  def member_ids(%{"stakeholders" => %{"action" => action} = block} = descriptor)
      when is_binary(action) do
    spec = %{
      action: action,
      holder: block["holder"],
      level: block["level"],
      plane_id: descriptor["plane"],
      capabilities: block["capabilities"] || [],
      roles: block["roles"] || (block["sources"] || %{})["role"] || [],
      floor: block["floor"] || [],
      performers: block["performers"] || [],
      active: false
    }

    {:ok, resolve(spec).roster}
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  def member_ids(_descriptor), do: {:error, :no_stakeholders}

  @spec descriptor_block(resolution(), map()) :: map()
  def descriptor_block(%{} = resolution, spec) when is_map(spec) do
    %{
      "action" => resolution.action,
      "holder" => resolution.holder,
      "level" => resolution.level,
      "planes" => resolution.planes,
      "sources" => resolution.sources,
      "active_now" => resolution.active_now,
      "capabilities" =>
        spec |> Map.get(:capabilities, []) |> List.wrap() |> Enum.map(&to_string/1),
      "roles" => spec |> Map.get(:roles, []) |> List.wrap() |> Enum.map(&to_string/1),
      "floor" => spec |> Map.get(:floor, []) |> List.wrap() |> Enum.map(&to_string/1),
      "performers" => Map.get(resolution, :performers, [])
    }
  end

  @spec active_actors() :: [String.t()]
  def active_actors do
    Crane.JobRegistry
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.flat_map(fn job_id ->
      case safe_meta(job_id) do
        %{actor_id: actor} when is_binary(actor) and actor != "" -> [actor]
        %{"actor_id" => actor} when is_binary(actor) and actor != "" -> [actor]
        _ -> []
      end
    end)
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("stakeholders.active_actors", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("stakeholders.active_actors", {:exit, reason})
      []
  end

  @spec bound_planes([String.t()], String.t() | nil, atom()) :: [String.t()]
  def bound_planes(tags, plane_id, level \\ :plane)

  def bound_planes(tags, plane_id, :plane) when is_list(tags) do
    by_capability =
      Planes.list_by_status(:active)
      |> Enum.filter(fn plane ->
        Enum.any?(plane.bindings || [], fn
          %{"type" => "capability", "ref" => ref} -> ref in tags
          _ -> false
        end)
      end)
      |> Enum.map(& &1.id)

    own = if is_binary(plane_id) and plane_id != "", do: [plane_id], else: []

    (by_capability ++ own) |> Enum.uniq() |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("stakeholders.bound_planes", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("stakeholders.bound_planes", {:exit, reason})
      []
  end

  def bound_planes(_tags, _plane_id, _level), do: []

  defp level_members(:plane, planes, holder) do
    planes
    |> Enum.flat_map(&safe_members({:plane, &1}))
    |> Enum.uniq()
    |> List.delete(holder)
    |> Enum.filter(&voter?/1)
  end

  defp level_members(:graph, _planes, holder) when is_binary(holder) do
    safe_members({:graph, holder}) |> List.delete(holder) |> Enum.filter(&voter?/1)
  end

  defp level_members(:global, _planes, holder) do
    safe_members(:global) |> List.delete(holder) |> Enum.filter(&voter?/1)
  end

  defp level_members(_, _, _), do: []

  defp capability_members(tags, holder) do
    tags
    |> Enum.flat_map(fn tag ->
      tag
      |> safe_who_knows()
      |> Enum.filter(&voter_entry?/1)
      |> Enum.map(& &1.id)
    end)
    |> Enum.uniq()
    |> List.delete(holder)
  end

  defp neighborhood_members(holder) when is_binary(holder) do
    case safe_soul(holder) do
      soul when is_map(soul) ->
        (Map.get(soul, :neighborhood) || Map.get(soul, "neighborhood") || [])
        |> Enum.map(&to_string/1)
        |> Enum.uniq()
        |> List.delete(holder)
        |> Enum.filter(&voter?/1)

      _ ->
        []
    end
  end

  defp neighborhood_members(_), do: []

  @spec voter?(term()) :: boolean()
  def voter?(id) when is_binary(id) do
    Standing.attested?(id) and
      case safe_soul(id) do
        soul when is_map(soul) ->
          status = to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")
          agency = Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0
          status in @acting and is_integer(agency) and agency >= 1

        _ ->
          false
      end
  end

  def voter?(_), do: false

  defp voter_entry?(%{id: id, status: status, agency_level: agency}) when is_binary(id) do
    to_string(status) in @acting and is_integer(agency) and agency >= 1 and Standing.attested?(id)
  end

  defp voter_entry?(_), do: false

  defp safe_members(scope) do
    Scope.members(scope)
  rescue
    e ->
      Crane.FailSoft.record("stakeholders.safe_members", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("stakeholders.safe_members", {:exit, reason})
      []
  end

  defp safe_who_knows(tag) do
    EDS.who_knows(tag)
  rescue
    e ->
      Crane.FailSoft.record("stakeholders.safe_who_knows", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("stakeholders.safe_who_knows", {:exit, reason})
      []
  end

  defp safe_soul(id) do
    EDS.get_soul(id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp safe_meta(job_id) do
    Crane.ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("stakeholders.safe_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("stakeholders.safe_meta", {:exit, reason})
      %{}
  end

  defp level_of(level) when level in @levels, do: level
  defp level_of("plane"), do: :plane
  defp level_of("graph"), do: :graph
  defp level_of("global"), do: :global
  defp level_of(_), do: :plane

  defp normalize_holder(h) when is_binary(h) and h != "", do: h
  defp normalize_holder(_), do: nil
end
