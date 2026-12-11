# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Planes do
  @moduledoc """
  Owns the registry of planes, named scopes that group actors and initiatives through bindings
  and carry a behavior overlay. The GenServer keeps plane records in an ETS table, persists
  them to a JSON file with atomic writes, and seeds built-in planes and configured bindings at
  startup. Dissolving a plane requires either a live inheriting plane or a passed, un-enacted
  plane-dissolution pipeline as sign-off; dissolution also cascades to contingent groups,
  notifies their members, opens rescope votes for spared groups, and moves bindings to the
  inheritor. Mode and consumer settings for the self-improvement loop are resolved from plane
  overlays, with fallbacks to application config.
  - create/1, get/1, list/0 and list_by_status/1 read and create plane records
  - add_binding/2 and remove_binding/3 manage binding entries on a plane
  - update_overlay/2 replaces a plane's behavior overlay
  - dissolve/2 retires a plane under the authorization rules above
  - member_ids/1 and planes_for_initiative/1 query membership; mode_map/0 and
    eligibility_consumer/2 resolve loop settings
  """

  use GenServer
  require Logger

  alias Crane.Plane

  @table :crane_planes
  @builtins [
    %{
      id: "self-improvement",
      name: "Self-improvement plane",
      overlay: %{
        "behavior" => %{
          "*" => %{
            "mode_flag" => "curiosity_loop_mode",
            "eligibility_consumer" => "curiosity_loop",
            "observe_gap_id" => "curiosity_plane_observe",
            "realized_by" => "Crane.Improvement.CuriosityLoop"
          }
        }
      }
    }
  ]
  @legacy_mode_flags [:curiosity_loop_mode]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec create(map()) :: {:ok, Plane.t()} | {:error, :duplicate_id}
  def create(attrs) when is_map(attrs) do
    GenServer.call(__MODULE__, {:create, attrs})
  end

  @spec get(String.t()) :: Plane.t() | nil
  def get(id) do
    case :ets.lookup(@table, id) do
      [{^id, plane}] -> plane
      [] -> nil
    end
  end

  @spec list() :: [Plane.t()]
  def list do
    :ets.tab2list(@table) |> Enum.map(fn {_id, plane} -> plane end)
  end

  @spec list_by_status(Plane.status()) :: [Plane.t()]
  def list_by_status(status) when is_atom(status) do
    :ets.tab2list(@table)
    |> Enum.flat_map(fn {_id, plane} ->
      if plane.status == status, do: [plane], else: []
    end)
  end

  @spec update_status(String.t(), Plane.status()) ::
          :ok | {:error, :not_found} | {:error, :invalid_status}
  def update_status(id, status) do
    if Plane.valid_status?(status) do
      GenServer.call(__MODULE__, {:update_status, id, status})
    else
      {:error, :invalid_status}
    end
  end

  @spec dissolve(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def dissolve(id, opts \\ []) when is_binary(id) do
    case get(id) do
      nil ->
        {:error, :not_found}

      %Plane{status: :dissolved} ->
        {:error, :already_dissolved}

      %Plane{} = plane ->
        with {:ok, authority} <- dissolution_authority(plane, opts),
             {:ok, cascade} <- dissolve_contingent_groups(id, opts) do
          notify_dissolved_members(id, cascade.dissolved, opts)

          case update_status(id, :dissolved) do
            :ok ->
              inherited = inherit_bindings(plane, authority.inheritor)
              votes = open_rescope_votes(id, cascade.spared, opts)
              burn_signoff(authority.signoff, id, opts)

              {:ok,
               %{
                 plane: id,
                 authorized_by: authority.authorized_by,
                 groups_dissolved: Enum.map(cascade.dissolved, & &1.id),
                 rescope_votes: votes,
                 bindings_inherited: inherited
               }}

            {:error, reason} ->
              Logger.error(
                "[planes] dissolved #{length(cascade.dissolved)} group(s) contingent on #{id}, " <>
                  "but marking the plane dissolved failed: #{inspect(reason)} — re-run dissolve/2"
              )

              {:error, reason}
          end
        end
    end
  end

  defp dissolution_authority(%Plane{} = plane, opts) do
    inheritor = Keyword.get(opts, :inherits_to)
    signoff = Keyword.get(opts, :signoff)

    with {:ok, inheritor_check} <- check_inheritor(inheritor, plane.id),
         {:ok, signoff_check} <- check_signoff(signoff, plane.id, opts) do
      checks = %{
        inheritor: inheritor_check,
        purpose: if(plane.purpose == :temporary, do: :ok, else: {:standing, plane.purpose}),
        signoff: signoff_check
      }

      authorized = for {cond_name, :ok} <- checks, do: cond_name

      case authorized do
        [] ->
          {:error,
           {:dissolution_not_authorized,
            %{
              inheritor: "supply inherits_to: a live plane id to move this plane's bindings to",
              purpose: "the plane's own record would need purpose: :temporary (it is :standing)",
              signoff:
                "supply signoff: a passed, un-enacted :plane_dissolution pipeline id " <>
                  "(Crane.Governance.PlaneDissolution.propose/3 — the user sign-off path)"
            }}}

        granted ->
          {:ok,
           %{
             authorized_by: granted,
             inheritor: if(inheritor_check == :ok, do: inheritor),
             signoff: if(signoff_check == :ok, do: signoff)
           }}
      end
    end
  end

  defp check_inheritor(nil, _plane_id), do: {:ok, :none_supplied}

  defp check_inheritor(inheritor, plane_id) when is_binary(inheritor) do
    cond do
      inheritor == plane_id ->
        {:error, {:invalid_inheritor, :self_inheritance}}

      true ->
        case get(inheritor) do
          %Plane{status: :active} -> {:ok, :ok}
          %Plane{status: status} -> {:error, {:invalid_inheritor, {:not_live, inheritor, status}}}
          nil -> {:error, {:invalid_inheritor, {:unknown_plane, inheritor}}}
        end
    end
  end

  defp check_inheritor(other, _plane_id),
    do: {:error, {:invalid_inheritor, {:not_a_plane_id, other}}}

  defp check_signoff(nil, _plane_id, _opts), do: {:ok, :none_supplied}

  defp check_signoff(pipeline_id, plane_id, opts) when is_binary(pipeline_id) do
    alias Crane.Governance.Pipeline, as: P

    pipelines = Keyword.get(opts, :pipelines, Crane.Governance.PipelineServer)

    case Crane.Governance.PipelineServer.get(pipelines, pipeline_id) do
      %P{
        kind: :plane_dissolution,
        status: :passed,
        enacted_at: nil,
        subject: %{"plane" => ^plane_id}
      } ->
        {:ok, :ok}

      %P{kind: :plane_dissolution, enacted_at: spent} when not is_nil(spent) ->
        {:error, {:invalid_signoff, {:already_spent, spent}}}

      %P{kind: :plane_dissolution, status: :passed, subject: subject} ->
        {:error, {:invalid_signoff, {:signs_off_other_plane, subject["plane"]}}}

      %P{kind: :plane_dissolution, status: status} ->
        {:error, {:invalid_signoff, {:not_passed, status}}}

      %P{kind: kind} ->
        {:error, {:invalid_signoff, {:not_a_plane_dissolution, kind}}}

      nil ->
        {:error, {:invalid_signoff, :not_found}}
    end
  rescue
    _ -> {:error, {:invalid_signoff, :pipelines_unavailable}}
  catch
    :exit, _ -> {:error, {:invalid_signoff, :pipelines_unavailable}}
  end

  defp check_signoff(other, _plane_id, _opts),
    do: {:error, {:invalid_signoff, {:not_a_pipeline_id, other}}}

  defp inherit_bindings(_plane, nil), do: 0

  defp inherit_bindings(%Plane{id: id, bindings: bindings}, inheritor) do
    moved =
      Enum.count(bindings, fn binding ->
        add_binding(inheritor, binding) == :ok
      end)

    if moved < length(bindings) do
      Logger.error(
        "[planes] only #{moved}/#{length(bindings)} binding(s) of dissolved #{id} reached " <>
          "inheritor #{inheritor} — re-run add_binding for the rest (dedup makes it safe)"
      )
    end

    moved
  end

  defp burn_signoff(nil, _plane_id, _opts), do: :ok

  defp burn_signoff(pipeline_id, plane_id, opts) do
    pipelines = Keyword.get(opts, :pipelines, Crane.Governance.PipelineServer)

    case Crane.Governance.PipelineServer.enact(pipelines, pipeline_id) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[planes] plane #{plane_id} dissolved under signoff #{pipeline_id}, but burning the " <>
            "sign-off failed: #{inspect(reason)} — mark it enacted manually or it stays spendable"
        )
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp dissolve_contingent_groups(plane_id, opts) do
    server = Keyword.get(opts, :groups, Crane.GroupsServer)
    live = live_plane_ids(plane_id)

    case Crane.GroupsServer.dissolve_for_plane(
           server,
           plane_id,
           Keyword.put(opts, :live_planes, live)
         ) do
      {:ok, %{dissolved: _, spared: _} = cascade} -> {:ok, cascade}
      other -> {:error, {:groups_refused, other}}
    end
  rescue
    _ -> {:error, :groups_unavailable}
  catch
    :exit, _ -> {:error, :groups_unavailable}
  end

  defp live_plane_ids(dissolving_id) do
    list()
    |> Enum.reject(&(&1.status == :dissolved or &1.id == dissolving_id))
    |> Enum.map(& &1.id)
  end

  defp notify_dissolved_members(plane_id, dissolved, opts) do
    reason = Keyword.get(opts, :reason, "plane_dissolved")

    notify =
      Keyword.get(opts, :notify_fn, fn group ->
        Crane.StatusChangeNotifier.notify_all(
          group.members,
          "group_dissolved",
          "Your group '#{group.id}' was dissolved.",
          "Its only live plane ('#{plane_id}') was dissolved (#{reason}). " <>
            "Membership rosters, neighbourhoods and your other groups are untouched.",
          source: "system:plane_dissolution"
        )
      end)

    Enum.each(dissolved, fn group ->
      try do
        notify.(group)
      rescue
        e ->
          Logger.error(
            "[planes] status-change notification for dissolved group #{group.id} failed " <>
              "(members: #{inspect(group.members)}): #{Exception.message(e)}"
          )
      catch
        :exit, reason_ ->
          Logger.error(
            "[planes] status-change notification for dissolved group #{group.id} failed: #{inspect(reason_)}"
          )
      end
    end)
  end

  defp open_rescope_votes(plane_id, spared, opts) do
    reason = Keyword.get(opts, :reason, "plane_dissolved")

    propose =
      Keyword.get(opts, :rescope_fn, fn group ->
        Crane.Governance.GroupRescope.propose_for_dissolution(group.id, plane_id,
          remaining_live_planes: group.remaining_live_planes,
          reason: reason
        )
      end)

    Enum.flat_map(spared, fn group ->
      case propose.(group) do
        {:ok, pipeline} ->
          [pipeline.id]

        {:error, why} ->
          Logger.error(
            "[planes] plane #{plane_id} dissolved but the rescope-or-dissolve vote for " <>
              "cross-plane group #{group.id} could not be opened: #{inspect(why)} — " <>
              "the group still names the dead plane; re-propose via GroupRescope"
          )

          []
      end
    end)
  rescue
    e ->
      Logger.error(
        "[planes] opening rescope votes for #{plane_id} failed: #{Exception.message(e)}"
      )

      []
  catch
    :exit, reason_ ->
      Logger.error("[planes] opening rescope votes for #{plane_id} failed: #{inspect(reason_)}")
      []
  end

  @spec add_binding(String.t(), map()) :: :ok | {:error, term()}
  def add_binding(id, attrs) when is_map(attrs) do
    case Plane.normalize_binding(attrs) do
      {:ok, binding} -> GenServer.call(__MODULE__, {:add_binding, id, binding})
      {:error, _reason} = error -> error
    end
  end

  @spec seed_bindings(%{String.t() => [String.t()]}) :: %{String.t() => [String.t()]}
  def seed_bindings(roster) when is_map(roster) do
    GenServer.call(__MODULE__, {:seed_bindings, roster})
  end

  @spec seed_bindings_config() :: %{String.t() => [String.t()]}
  def seed_bindings_config do
    case Application.get_env(:crane, :plane_seed_bindings) do
      %{} = m -> m
      _ -> %{}
    end
  end

  @spec remove_binding(String.t(), String.t(), String.t()) :: :ok | {:error, :not_found}
  def remove_binding(id, type, ref) when is_binary(type) and is_binary(ref) do
    GenServer.call(__MODULE__, {:remove_binding, id, type, ref})
  end

  @spec update_overlay(String.t(), map()) :: :ok | {:error, term()}
  def update_overlay(id, overlay) when is_map(overlay) do
    case Plane.normalize_overlay(overlay) do
      {:ok, normalized} -> GenServer.call(__MODULE__, {:update_overlay, id, normalized})
      {:error, _reason} = error -> error
    end
  end

  @spec member_ids_of(String.t()) :: [String.t()]
  def member_ids_of(plane_id) when is_binary(plane_id) do
    case get(plane_id) do
      %Plane{bindings: bindings} ->
        bindings
        |> Enum.flat_map(fn
          %{"type" => "actor", "ref" => ref} when is_binary(ref) -> [ref]
          _ -> []
        end)
        |> Enum.uniq()
        |> Enum.sort()

      nil ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("planes.member_ids_of", e)
      []
  end

  def member_ids_of(_other), do: []

  @spec member_ids(map()) :: {:ok, [String.t()]} | {:error, term()}
  def member_ids(%{"plane" => plane_id}) when is_binary(plane_id) do
    case get(plane_id) do
      %Plane{} -> {:ok, member_ids_of(plane_id)}
      nil -> {:error, {:unknown_plane, plane_id}}
    end
  end

  def member_ids(_descriptor), do: {:error, :no_plane_in_descriptor}

  @spec planes_for_initiative(String.t()) :: [String.t()]
  def planes_for_initiative(initiative_id) when is_binary(initiative_id) do
    list()
    |> Enum.filter(fn plane ->
      plane.status == :active and
        Enum.any?(plane.bindings, fn
          %{"type" => "initiative", "ref" => ^initiative_id} -> true
          _ -> false
        end)
    end)
    |> Enum.map(& &1.id)
    |> Enum.sort()
  rescue
    e ->
      Crane.FailSoft.record("planes.planes_for_initiative", e)
      []
  end

  def planes_for_initiative(_other), do: []

  @spec provenance_stamp(String.t() | nil) :: map()
  def provenance_stamp(initiative_id) when is_binary(initiative_id) do
    case planes_for_initiative(initiative_id) do
      [] -> %{}
      ids -> %{"planes" => ids}
    end
  end

  def provenance_stamp(_other), do: %{}

  @spec mode_map() :: %{atom() => atom()}
  def mode_map do
    modes =
      list()
      |> Enum.reduce(%{}, fn plane, acc ->
        with flag when is_binary(flag) <- behavior_setting(plane, "mode_flag"),
             flag_atom when not is_nil(flag_atom) <- mode_flag_atom(flag) do
          Map.put(acc, flag_atom, Application.get_env(:crane, flag_atom, :observe))
        else
          _ -> acc
        end
      end)

    if modes == %{}, do: legacy_mode_map(), else: modes
  rescue
    _ -> legacy_mode_map()
  end

  @spec eligibility_consumer(String.t(), atom()) :: atom()
  def eligibility_consumer(plane_id, fallback) when is_atom(fallback) do
    case behavior_setting(get(plane_id), "eligibility_consumer") do
      consumer when is_binary(consumer) -> consumer_atom(consumer) || fallback
      _ -> fallback
    end
  rescue
    _ -> fallback
  end

  @spec observe_gap_id(atom()) :: String.t()
  def observe_gap_id(mode_flag) when is_atom(mode_flag) do
    flag = Atom.to_string(mode_flag)

    Enum.find_value(list(), fn plane ->
      if behavior_setting(plane, "mode_flag") == flag,
        do: behavior_setting(plane, "observe_gap_id")
    end) || "#{flag}_observe"
  rescue
    _ -> "#{mode_flag}_observe"
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    path = Application.get_env(:crane, :planes_path, "/data/planes.json")
    state = load_from_file(path)
    state = seed_builtins(state)
    state = apply_seed_bindings(state, seed_bindings_config())
    Logger.info("[planes] loaded #{map_size(state.items)} planes from #{path}")
    {:ok, state}
  end

  @impl true
  def handle_call({:create, attrs}, _from, state) do
    plane = Plane.new(attrs)

    if Map.has_key?(state.items, plane.id) do
      {:reply, {:error, :duplicate_id}, state}
    else
      :ets.insert(@table, {plane.id, plane})
      new_state = %{state | items: Map.put(state.items, plane.id, plane)}
      persist(new_state)
      {:reply, {:ok, plane}, new_state}
    end
  end

  def handle_call({:update_status, id, status}, _from, state) do
    update_and_persist(state, id, fn plane -> %{plane | status: status} end)
  end

  def handle_call({:add_binding, id, binding}, _from, state) do
    update_and_persist(state, id, fn plane ->
      %{plane | bindings: Enum.uniq(plane.bindings ++ [binding])}
    end)
  end

  def handle_call({:seed_bindings, roster}, _from, state) do
    before = state.items
    new_state = apply_seed_bindings(state, roster)

    added =
      new_state.items
      |> Enum.flat_map(fn {id, plane} ->
        old_refs = actor_refs(Map.get(before, id))
        new_refs = actor_refs(plane) -- old_refs
        if new_refs == [], do: [], else: [{id, new_refs}]
      end)
      |> Map.new()

    {:reply, added, new_state}
  end

  def handle_call({:remove_binding, id, type, ref}, _from, state) do
    update_and_persist(state, id, fn plane ->
      remaining =
        Enum.reject(plane.bindings, fn b -> b["type"] == type and b["ref"] == ref end)

      %{plane | bindings: remaining}
    end)
  end

  def handle_call({:update_overlay, id, overlay}, _from, state) do
    update_and_persist(state, id, fn plane -> %{plane | overlay: overlay} end)
  end

  defp behavior_setting(nil, _key), do: nil

  defp behavior_setting(%Plane{overlay: overlay}, key) do
    case overlay do
      %{"behavior" => %{"*" => %{^key => value}}} -> value
      _ -> nil
    end
  end

  defp legacy_mode_map do
    Map.new(@legacy_mode_flags, fn flag ->
      {flag, Application.get_env(:crane, flag, :observe)}
    end)
  end

  defp mode_flag_atom("curiosity_loop_mode"), do: :curiosity_loop_mode
  defp mode_flag_atom(_other), do: nil

  defp consumer_atom("curiosity_loop"), do: :curiosity_loop
  defp consumer_atom(_other), do: nil

  defp update_and_persist(state, id, updater) do
    case Map.fetch(state.items, id) do
      {:ok, plane} ->
        updated = updater.(plane) |> Map.put(:updated_at, Crane.Initiative.iso_now())
        :ets.insert(@table, {id, updated})
        new_state = %{state | items: Map.put(state.items, id, updated)}
        persist(new_state)
        {:reply, :ok, new_state}

      :error ->
        {:reply, {:error, :not_found}, state}
    end
  end

  defp apply_seed_bindings(state, roster) when map_size(roster) == 0, do: state

  defp apply_seed_bindings(state, roster) do
    {items, changed} =
      Enum.reduce(roster, {state.items, false}, fn {plane_id, actors}, {items, changed} ->
        case Map.fetch(items, to_string(plane_id)) do
          {:ok, plane} when is_list(actors) ->
            existing = actor_refs(plane)

            missing =
              actors
              |> Enum.map(&to_string/1)
              |> Enum.uniq()
              |> Enum.reject(&(&1 == "" or &1 in existing))

            if missing == [] do
              {items, changed}
            else
              bindings = plane.bindings ++ Enum.map(missing, &%{"type" => "actor", "ref" => &1})
              updated = %{plane | bindings: bindings, updated_at: Crane.Initiative.iso_now()}
              :ets.insert(@table, {plane.id, updated})

              Logger.info(
                "[planes] seeded #{length(missing)} actor binding(s) into #{plane.id}: #{inspect(missing)}"
              )

              {Map.put(items, plane.id, updated), true}
            end

          _ ->
            {items, changed}
        end
      end)

    if changed do
      new_state = %{state | items: items}
      persist(new_state)
      new_state
    else
      state
    end
  end

  defp actor_refs(%Plane{bindings: bindings}) do
    Enum.flat_map(bindings, fn
      %{"type" => "actor", "ref" => ref} when is_binary(ref) -> [ref]
      _ -> []
    end)
  end

  defp actor_refs(_), do: []

  defp seed_builtins(state) do
    missing = Enum.reject(@builtins, fn attrs -> Map.has_key?(state.items, attrs.id) end)

    if missing == [] do
      state
    else
      now = Crane.Initiative.iso_now()

      seeded =
        Enum.reduce(missing, state.items, fn attrs, items ->
          {:ok, overlay} = Plane.normalize_overlay(attrs.overlay)

          plane = %Plane{
            id: attrs.id,
            name: attrs.name,
            status: :active,
            origin: :builtin,
            origin_ref: Map.get(attrs, :origin_ref, "builtin"),
            overlay: overlay,
            bindings: [],
            created_at: now,
            updated_at: now
          }

          :ets.insert(@table, {plane.id, plane})
          Map.put(items, plane.id, plane)
        end)

      new_state = %{state | items: seeded}
      persist(new_state)
      Logger.info("[planes] seeded #{length(missing)} builtin plane(s)")
      new_state
    end
  end

  defp load_from_file(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, parsed} <- Jason.decode(raw) do
      items =
        (parsed["planes"] || [])
        |> Enum.map(fn item ->
          plane = Plane.from_json_map(item)
          {plane.id, plane}
        end)
        |> Enum.into(%{})

      Enum.each(items, fn {id, plane} -> :ets.insert(@table, {id, plane}) end)

      %{path: path, items: items, meta: Map.drop(parsed, ["planes"])}
    else
      {:error, :enoent} ->
        Logger.warning("[planes] planes.json not found at #{path} — starting empty")
        %{path: path, items: %{}, meta: %{"version" => "1"}}

      {:error, reason} ->
        Logger.error("[planes] failed to parse planes.json: #{inspect(reason)}")
        %{path: path, items: %{}, meta: %{"version" => "1"}}
    end
  end

  defp persist(%{path: path, items: items, meta: meta}) do
    updated =
      Map.merge(meta, %{
        "updated_at" => DateTime.to_iso8601(DateTime.utc_now()),
        "planes" => Map.values(items)
      })

    case Jason.encode(updated, pretty: true) do
      {:ok, json} ->
        tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"

        try do
          File.write!(tmp_path, json <> "\n")
          File.rename!(tmp_path, path)
        rescue
          e ->
            File.rm(tmp_path)
            Logger.error("[planes] atomic persist failed: #{Exception.message(e)}")
        end

      {:error, reason} ->
        Logger.error("[planes] JSON encode failed: #{inspect(reason)}")
    end
  end
end
