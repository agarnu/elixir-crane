# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Groups do
  @moduledoc """
  In-memory registry of agent groups. Each group has members, an optional time-limited leader
  lease, a lifecycle status (open, dormant, dissolved, formalized), and a scope over zero or
  more planes. Mutating functions return the updated registry along with event tuples, and
  from_events/1 rebuilds state by replaying those events. The module also runs sweeps that
  expire leader leases and decay inactive groups, and answers whether a leader may assign work
  to a member.
  - form/3, join/4, leave/4: membership, subject to size caps
  - open_leadership/3, elect_leader/4, rebuke_leader/3: leadership lifecycle
  - sweep/2: expires leases and decays groups by inactivity
  - affected_by_plane/3, dissolve_for_plane/3: plane-scoped dissolution
  - Config keys: :groups_enabled, :group_cap, :actor_group_cap, :group_decay_days,
    :group_leader_term_days
  """

  @default_group_cap 100
  @default_actor_group_cap 10
  @default_decay_days 14
  @default_leader_term_days 14
  @max_name_bytes 200
  @max_purpose_bytes 500
  @max_planes 10

  @statuses [:open, :dormant, :dissolved, :formalized]
  @scope_kinds [:free_floating, :plane, :cross_plane]

  @type status :: :open | :dormant | :dissolved | :formalized
  @type scope_kind :: :free_floating | :plane | :cross_plane
  @type group :: %{
          id: String.t(),
          name: String.t(),
          purpose: String.t() | nil,
          status: status(),
          members: [String.t()],
          leader: String.t() | nil,
          leader_since: String.t() | nil,
          leader_expires_at: String.t() | nil,
          leader_pipeline: String.t() | nil,
          leadership_opted_in: boolean(),
          leadership_pipeline: String.t() | nil,
          planes: [String.t()],
          cross_plane: boolean(),
          plane_ref: String.t() | nil,
          created_by: String.t(),
          created_at: String.t(),
          updated_at: String.t(),
          last_activity_at: String.t()
        }
  @type t :: %__MODULE__{}
  @type event :: {String.t(), map()}

  defstruct groups: %{}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @spec form(t(), String.t(), map() | keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def form(%__MODULE__{} = g, id, attrs) do
    attrs = Map.new(attrs)
    name = attrs[:name]
    created_by = attrs[:created_by]
    caps = Map.get(attrs, :caps, [])

    initial =
      [created_by | List.wrap(Map.get(attrs, :members, []))]
      |> Enum.filter(&valid_actor?/1)
      |> Enum.uniq()

    planes = normalize_planes(attrs)
    cross_plane? = Map.get(attrs, :cross_plane, false) == true

    cond do
      not (is_binary(id) and id != "") ->
        {:error, :bad_id}

      Map.has_key?(g.groups, id) ->
        {:error, {:group_exists, id}}

      not (is_binary(name) and String.trim(name) != "") ->
        {:error, :bad_name}

      byte_size(name) > @max_name_bytes ->
        {:error, {:name_too_long, @max_name_bytes}}

      not valid_purpose?(attrs[:purpose]) ->
        {:error, {:purpose_too_long, @max_purpose_bytes}}

      not valid_actor?(created_by) ->
        {:error, :created_by_required}

      length(planes) > @max_planes ->
        {:error, {:too_many_planes, @max_planes}}

      length(planes) > 1 and not cross_plane? ->
        {:error, {:cross_plane_requires_ack, planes}}

      active_count(g) >= group_cap(caps) ->
        {:error, {:group_cap, group_cap(caps)}}

      membership_count(g, created_by) >= actor_group_cap(caps) ->
        {:error, {:actor_group_cap, actor_group_cap(caps)}}

      true ->
        at = Map.get(attrs, :at) || now()

        group = %{
          id: id,
          name: name,
          purpose: normalize_purpose(attrs[:purpose]),
          status: :open,
          members: initial,
          leader: nil,
          leader_since: nil,
          leader_expires_at: nil,
          leader_pipeline: nil,
          leadership_opted_in: false,
          leadership_pipeline: nil,
          planes: planes,
          cross_plane: length(planes) > 1,
          plane_ref: nil,
          created_by: created_by,
          created_at: at,
          updated_at: at,
          last_activity_at: at
        }

        {:ok, put(g, group),
         [
           {"group_formed",
            %{
              "id" => id,
              "name" => name,
              "purpose" => group.purpose,
              "members" => initial,
              "planes" => planes,
              "cross_plane" => group.cross_plane,
              "created_by" => created_by
            }}
         ]}
    end
  end

  @spec join(t(), String.t(), String.t(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def join(%__MODULE__{} = g, id, actor, opts \\ []) do
    with {:ok, group} <- fetch_joinable(g, id),
         :ok <- check_actor(actor),
         :ok <- check_actor_cap(g, actor, group, opts) do
      if actor in group.members do
        {:ok, g, []}
      else
        at = Keyword.get(opts, :at) || now()
        {revived, revive_events} = revive(group, id, at)

        group = %{revived | members: revived.members ++ [actor]} |> touch(at)

        {:ok, put(g, group),
         revive_events ++ [{"member_joined", %{"id" => id, "actor" => actor}}]}
      end
    end
  end

  @spec leave(t(), String.t(), String.t(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def leave(%__MODULE__{} = g, id, actor, opts \\ []) do
    with {:ok, group} <- fetch_live(g, id) do
      if actor not in group.members do
        {:error, {:not_a_member, actor}}
      else
        at = Keyword.get(opts, :at) || now()
        members = List.delete(group.members, actor)

        {group, vacated} =
          if group.leader == actor do
            {clear_lease(group),
             [
               {"leader_lease_expired",
                %{"id" => id, "leader" => actor, "reason" => "left_group"}}
             ]}
          else
            {group, []}
          end

        group = %{group | members: members} |> touch(at)

        {:ok, put(g, group), [{"member_left", %{"id" => id, "actor" => actor}}] ++ vacated}
      end
    end
  end

  @spec open_leadership(t(), String.t(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def open_leadership(%__MODULE__{} = g, id, opts \\ []) do
    with {:ok, group} <- fetch_live(g, id) do
      if group.leadership_opted_in do
        {:error, :leadership_already_opted_in}
      else
        at = Keyword.get(opts, :at) || now()
        {revived, revive_events} = revive(group, id, at)

        group =
          %{
            revived
            | leadership_opted_in: true,
              leadership_pipeline: Keyword.get(opts, :pipeline)
          }
          |> touch(at)

        {:ok, put(g, group),
         revive_events ++
           [{"leadership_opened", %{"id" => id, "pipeline" => group.leadership_pipeline}}]}
      end
    end
  end

  @spec revert_leadership(t(), String.t(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def revert_leadership(%__MODULE__{} = g, id, opts \\ []) do
    with {:ok, group} <- fetch_live(g, id) do
      if not group.leadership_opted_in do
        {:error, :leadership_not_opted_in}
      else
        at = Keyword.get(opts, :at) || now()
        leader = group.leader

        group =
          %{clear_lease(group) | leadership_opted_in: false, leadership_pipeline: nil}
          |> touch(at)

        {:ok, put(g, group),
         [
           {"leadership_reverted",
            %{"id" => id, "leader" => leader, "pipeline" => Keyword.get(opts, :pipeline)}}
         ]}
      end
    end
  end

  @spec elect_leader(t(), String.t(), String.t(), keyword()) ::
          {:ok, t(), [event()]} | {:error, term()}
  def elect_leader(%__MODULE__{} = g, id, leader, opts \\ []) do
    with {:ok, group} <- fetch_live(g, id),
         :ok <- check_actor(leader) do
      cond do
        not group.leadership_opted_in ->
          {:error, :leadership_not_opted_in}

        leader not in group.members ->
          {:error, {:not_a_member, leader}}

        true ->
          at = Keyword.get(opts, :at) || now()
          expires = shift_days(at, leader_term_days(opts))
          {revived, revive_events} = revive(group, id, at)

          group =
            %{
              revived
              | leader: leader,
                leader_since: at,
                leader_expires_at: expires,
                leader_pipeline: Keyword.get(opts, :pipeline)
            }
            |> touch(at)

          {:ok, put(g, group),
           revive_events ++
             [
               {"leader_elected",
                %{
                  "id" => id,
                  "leader" => leader,
                  "expires_at" => expires,
                  "pipeline" => group.leader_pipeline
                }}
             ]}
      end
    end
  end

  @spec rebuke_leader(t(), String.t(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def rebuke_leader(%__MODULE__{} = g, id, opts \\ []) do
    with {:ok, group} <- fetch_live(g, id) do
      case group.leader do
        nil ->
          {:error, :no_leader}

        leader ->
          at = Keyword.get(opts, :at) || now()
          group = group |> clear_lease() |> touch(at)

          {:ok, put(g, group),
           [
             {"leader_rebuked",
              %{"id" => id, "leader" => leader, "pipeline" => Keyword.get(opts, :pipeline)}}
           ]}
      end
    end
  end

  @spec dissolve(t(), String.t(), keyword()) :: {:ok, t(), [event()]} | {:error, term()}
  def dissolve(%__MODULE__{} = g, id, opts \\ []) do
    with {:ok, group} <- fetch_live(g, id) do
      at = Keyword.get(opts, :at) || now()
      group = %{group | status: :dissolved} |> clear_lease() |> touch(at)

      {:ok, put(g, group),
       [
         {"group_dissolved",
          %{
            "id" => id,
            "by" => Keyword.get(opts, :by),
            "pipeline" => Keyword.get(opts, :pipeline),
            "reason" => Keyword.get(opts, :reason, "dissolved")
          }}
       ]}
    end
  end

  @spec affected_by_plane(t(), String.t(), [String.t()]) ::
          %{subsumed: [group()], spared: [group()]}
  def affected_by_plane(%__MODULE__{} = g, plane_id, live_planes)
      when is_binary(plane_id) and is_list(live_planes) do
    g.groups
    |> Map.values()
    |> Enum.filter(&(&1.status in [:open, :dormant] and in_plane?(&1, plane_id)))
    |> Enum.sort_by(& &1.id)
    |> Enum.split_with(fn grp ->
      not Enum.any?(grp.planes -- [plane_id], &(&1 in live_planes))
    end)
    |> then(fn {subsumed, spared} -> %{subsumed: subsumed, spared: spared} end)
  end

  @spec dissolve_for_plane(t(), String.t(), keyword()) :: {t(), [event()]}
  def dissolve_for_plane(%__MODULE__{} = g, plane_id, opts \\ []) when is_binary(plane_id) do
    at = Keyword.get(opts, :at) || now()
    live_planes = Keyword.get(opts, :live_planes, [])

    %{subsumed: subsumed} = affected_by_plane(g, plane_id, live_planes)

    Enum.reduce(subsumed, {g, []}, fn grp, {acc, events} ->
      dissolved = %{grp | status: :dissolved} |> clear_lease() |> touch(at)

      {put(acc, dissolved),
       events ++
         [
           {"group_dissolved",
            %{"id" => grp.id, "reason" => "plane_dissolved", "plane" => plane_id}}
         ]}
    end)
  end

  @spec rescope(t(), String.t(), String.t(), keyword()) ::
          {:ok, t(), [event()]} | {:error, term()}
  def rescope(%__MODULE__{} = g, id, plane_id, opts \\ []) when is_binary(plane_id) do
    with {:ok, group} <- fetch_live(g, id) do
      cond do
        plane_id not in group.planes ->
          {:error, {:plane_not_declared, plane_id}}

        group.planes == [plane_id] ->
          {:error, :cannot_rescope_to_nothing}

        true ->
          at = Keyword.get(opts, :at) || now()
          remaining = List.delete(group.planes, plane_id)

          group =
            %{group | planes: remaining, cross_plane: length(remaining) > 1}
            |> touch(at)

          {:ok, put(g, group),
           [
             {"group_rescoped",
              %{
                "id" => id,
                "dropped_plane" => plane_id,
                "remaining_planes" => remaining,
                "by" => Keyword.get(opts, :by),
                "pipeline" => Keyword.get(opts, :pipeline),
                "reason" => Keyword.get(opts, :reason, "plane_dissolved")
              }}
           ]}
      end
    end
  end

  @spec formalize(t(), String.t(), String.t(), keyword()) ::
          {:ok, t(), [event()]} | {:error, term()}
  def formalize(%__MODULE__{} = g, id, plane_ref, opts \\ []) do
    with {:ok, group} <- fetch_live(g, id) do
      if is_binary(plane_ref) and plane_ref != "" do
        at = Keyword.get(opts, :at) || now()
        group = %{group | status: :formalized, plane_ref: plane_ref} |> clear_lease() |> touch(at)

        {:ok, put(g, group),
         [
           {"group_formalized",
            %{"id" => id, "plane_ref" => plane_ref, "by" => Keyword.get(opts, :by)}}
         ]}
      else
        {:error, :bad_plane_ref}
      end
    end
  end

  @spec sweep(t(), keyword()) :: {t(), [event()]}
  def sweep(%__MODULE__{} = g, opts \\ []) do
    at = Keyword.get(opts, :at) || now()
    decay = decay_days(opts)

    Enum.reduce(g.groups, {g, []}, fn {id, group}, {acc, events} ->
      {group, lease_events} = expire_lease(group, id, at)
      {group, decay_events} = decay_status(group, id, at, decay)

      new_events = lease_events ++ decay_events

      if new_events == [] do
        {acc, events}
      else
        {put(acc, group), events ++ new_events}
      end
    end)
  end

  @spec note_activity(t(), String.t(), keyword()) :: t()
  def note_activity(%__MODULE__{} = g, id, opts \\ []) do
    case Map.fetch(g.groups, id) do
      {:ok, group} -> put(g, touch(group, Keyword.get(opts, :at) || now()))
      :error -> g
    end
  end

  defp expire_lease(%{leader: nil} = group, _id, _at), do: {group, []}

  defp expire_lease(group, id, at) do
    if lease_expired?(group, at) do
      {clear_lease(group),
       [
         {"leader_lease_expired",
          %{"id" => id, "leader" => group.leader, "reason" => "term_ended"}}
       ]}
    else
      {group, []}
    end
  end

  defp decay_status(%{status: :open} = group, id, at, decay) do
    if days_since(group.last_activity_at, at) >= decay do
      {%{group | status: :dormant, updated_at: at},
       [{"group_dormant", %{"id" => id, "since" => group.last_activity_at}}]}
    else
      {group, []}
    end
  end

  defp decay_status(%{status: :dormant} = group, id, at, decay) do
    if days_since(group.last_activity_at, at) >= decay * 2 do
      {%{group | status: :dissolved, updated_at: at},
       [{"group_dissolved", %{"id" => id, "reason" => "decayed"}}]}
    else
      {group, []}
    end
  end

  defp decay_status(group, _id, _at, _decay), do: {group, []}

  @spec assignment_authority(t(), String.t(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def assignment_authority(%__MODULE__{} = g, assigner, assignee, opts \\ []) do
    at = Keyword.get(opts, :at) || now()

    g.groups
    |> Enum.find(fn {_id, group} ->
      group.status == :open and group.leader == assigner and
        not lease_expired?(group, at) and assignee in group.members
    end)
    |> case do
      {id, _group} -> {:ok, id}
      nil -> {:error, explain_refusal(g, assigner, assignee, at)}
    end
  end

  defp explain_refusal(g, assigner, assignee, at) do
    led = for {_id, grp} <- g.groups, grp.leader == assigner, do: grp

    cond do
      led == [] ->
        :not_a_leader

      Enum.all?(led, &lease_expired?(&1, at)) ->
        :lease_expired

      Enum.all?(led, &(&1.status != :open)) ->
        :group_not_open

      true ->
        {:not_your_member, assignee}
    end
  end

  @spec get(t(), String.t()) :: group() | nil
  def get(%__MODULE__{} = g, id), do: Map.get(g.groups, id)

  @spec list(t(), keyword()) :: [group()]
  def list(%__MODULE__{} = g, opts \\ []) do
    all? = Keyword.get(opts, :all, false)
    plane = Keyword.get(opts, :plane)

    g.groups
    |> Map.values()
    |> Enum.filter(&(all? or &1.status in [:open, :dormant]))
    |> Enum.filter(&(is_nil(plane) or in_plane?(&1, plane)))
    |> Enum.sort_by(& &1.last_activity_at, :desc)
  end

  @spec groups_of(t(), String.t(), keyword()) :: [group()]
  def groups_of(%__MODULE__{} = g, actor, opts \\ []) do
    g |> list(opts) |> Enum.filter(&(actor in &1.members))
  end

  @spec scope_kind(group()) :: scope_kind()
  def scope_kind(%{planes: []}), do: :free_floating
  def scope_kind(%{planes: [_one]}), do: :plane
  def scope_kind(%{planes: planes}) when is_list(planes), do: :cross_plane
  def scope_kind(_), do: :free_floating

  @spec in_plane?(group(), String.t()) :: boolean()
  def in_plane?(%{planes: planes}, plane_id) when is_list(planes), do: plane_id in planes
  def in_plane?(_, _), do: false

  @spec member_ids(t(), String.t()) :: [String.t()]
  def member_ids(%__MODULE__{} = g, id) do
    case get(g, id) do
      nil -> []
      group -> group.members
    end
  end

  @spec member?(t(), String.t(), String.t()) :: boolean()
  def member?(%__MODULE__{} = g, id, actor), do: actor in member_ids(g, id)

  @spec leader_of(t(), String.t(), keyword()) :: String.t() | nil
  def leader_of(%__MODULE__{} = g, id, opts \\ []) do
    at = Keyword.get(opts, :at) || now()

    case get(g, id) do
      %{leader: leader} = group when not is_nil(leader) ->
        if lease_expired?(group, at), do: nil, else: leader

      _ ->
        nil
    end
  end

  @spec membership_count(t(), String.t()) :: non_neg_integer()
  def membership_count(%__MODULE__{} = g, actor) do
    Enum.count(g.groups, fn {_id, grp} ->
      grp.status in [:open, :dormant] and actor in grp.members
    end)
  end

  @spec active_count(t()) :: non_neg_integer()
  def active_count(%__MODULE__{} = g) do
    Enum.count(g.groups, fn {_id, grp} -> grp.status in [:open, :dormant] end)
  end

  @spec summary(group(), keyword()) :: map()
  def summary(group, opts \\ []) do
    at = Keyword.get(opts, :at) || now()
    live_leader = if lease_expired?(group, at), do: nil, else: group.leader

    %{
      id: group.id,
      name: group.name,
      purpose: group.purpose,
      status: to_string(group.status),
      members: group.members,
      member_count: length(group.members),
      leader: live_leader,
      leader_expires_at: live_leader && group.leader_expires_at,
      leadership_opted_in: group.leadership_opted_in,
      planes: group.planes,
      scope_kind: to_string(scope_kind(group)),
      cross_plane: group.cross_plane,
      last_activity_at: group.last_activity_at
    }
  end

  @spec from_events([{String.t(), map(), term()}]) :: t()
  def from_events(events) when is_list(events) do
    Enum.reduce(events, new(), fn
      {type, payload, at}, acc -> apply_replay(acc, type, stringify(payload), at)
      _other, acc -> acc
    end)
  end

  defp apply_replay(g, "group_formed", p, at) do
    id = p["id"]

    if is_binary(id) do
      at = to_iso(at)
      planes = normalize_planes(%{planes: p["planes"], plane_id: p["plane_id"]})

      put(g, %{
        id: id,
        name: p["name"],
        purpose: p["purpose"],
        status: :open,
        members: List.wrap(p["members"]),
        leader: nil,
        leader_since: nil,
        leader_expires_at: nil,
        leader_pipeline: nil,
        leadership_opted_in: false,
        leadership_pipeline: nil,
        planes: planes,
        cross_plane: length(planes) > 1,
        plane_ref: nil,
        created_by: p["created_by"],
        created_at: at,
        updated_at: at,
        last_activity_at: at
      })
    else
      g
    end
  end

  defp apply_replay(g, "member_joined", p, at) do
    update_replayed(g, p, fn grp ->
      members = if p["actor"] in grp.members, do: grp.members, else: grp.members ++ [p["actor"]]
      touch(%{grp | members: members}, to_iso(at))
    end)
  end

  defp apply_replay(g, "member_left", p, at) do
    update_replayed(g, p, fn grp ->
      touch(%{grp | members: List.delete(grp.members, p["actor"])}, to_iso(at))
    end)
  end

  defp apply_replay(g, "leadership_opened", p, at) do
    update_replayed(g, p, fn grp ->
      touch(
        %{
          grp
          | leadership_opted_in: true,
            leadership_pipeline: p["pipeline"],
            status: if(grp.status == :dormant, do: :open, else: grp.status)
        },
        to_iso(at)
      )
    end)
  end

  defp apply_replay(g, "leadership_reverted", p, at) do
    update_replayed(g, p, fn grp ->
      %{
        clear_lease(grp)
        | leadership_opted_in: false,
          leadership_pipeline: nil,
          updated_at: to_iso(at)
      }
    end)
  end

  defp apply_replay(g, "leader_elected", p, at) do
    update_replayed(g, p, fn grp ->
      touch(
        %{
          grp
          | leader: p["leader"],
            leader_since: to_iso(at),
            leader_expires_at: p["expires_at"],
            leader_pipeline: p["pipeline"],
            leadership_opted_in: true,
            status: if(grp.status == :dormant, do: :open, else: grp.status)
        },
        to_iso(at)
      )
    end)
  end

  defp apply_replay(g, type, p, at) when type in ["leader_lease_expired", "leader_rebuked"] do
    update_replayed(g, p, fn grp -> %{clear_lease(grp) | updated_at: to_iso(at)} end)
  end

  defp apply_replay(g, "group_dormant", p, at) do
    update_replayed(g, p, fn grp -> %{grp | status: :dormant, updated_at: to_iso(at)} end)
  end

  defp apply_replay(g, "group_revived", p, at) do
    update_replayed(g, p, fn grp -> touch(%{grp | status: :open}, to_iso(at)) end)
  end

  defp apply_replay(g, "group_rescoped", p, at) do
    update_replayed(g, p, fn grp ->
      remaining = List.wrap(p["remaining_planes"])
      touch(%{grp | planes: remaining, cross_plane: length(remaining) > 1}, to_iso(at))
    end)
  end

  defp apply_replay(g, "group_dissolved", p, at) do
    update_replayed(g, p, fn grp ->
      %{clear_lease(grp) | status: :dissolved, updated_at: to_iso(at)}
    end)
  end

  defp apply_replay(g, "group_formalized", p, at) do
    update_replayed(g, p, fn grp ->
      %{clear_lease(grp) | status: :formalized, plane_ref: p["plane_ref"], updated_at: to_iso(at)}
    end)
  end

  defp apply_replay(g, _unknown, _p, _at), do: g

  defp update_replayed(g, p, fun) do
    case Map.fetch(g.groups, p["id"]) do
      {:ok, group} -> put(g, fun.(group))
      :error -> g
    end
  end

  defp stringify(payload) when is_map(payload) do
    Map.new(payload, fn {k, v} -> {to_string(k), v} end)
  end

  defp stringify(_), do: %{}

  defp put(%__MODULE__{} = g, group), do: %{g | groups: Map.put(g.groups, group.id, group)}

  defp touch(group, at), do: %{group | updated_at: at, last_activity_at: at}

  defp clear_lease(group),
    do: %{group | leader: nil, leader_since: nil, leader_expires_at: nil, leader_pipeline: nil}

  defp revive(%{status: :dormant} = group, id, at),
    do: {%{group | status: :open}, [{"group_revived", %{"id" => id, "at" => at}}]}

  defp revive(group, _id, _at), do: {group, []}

  defp fetch_live(g, id) do
    case Map.fetch(g.groups, id) do
      {:ok, %{status: status} = group} when status in [:open, :dormant] -> {:ok, group}
      {:ok, %{status: status}} -> {:error, {:group_not_live, status}}
      :error -> {:error, {:unknown_group, id}}
    end
  end

  defp fetch_joinable(g, id), do: fetch_live(g, id)

  defp check_actor(actor), do: if(valid_actor?(actor), do: :ok, else: {:error, :bad_actor})

  defp check_actor_cap(g, actor, group, opts) do
    cap = actor_group_cap(opts)

    if actor in group.members or membership_count(g, actor) < cap do
      :ok
    else
      {:error, {:actor_group_cap, cap}}
    end
  end

  defp normalize_planes(attrs) do
    raw =
      case Map.get(attrs, :planes) do
        nil -> List.wrap(Map.get(attrs, :plane_id))
        planes -> List.wrap(planes)
      end

    raw
    |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
    |> Enum.map(&String.trim/1)
    |> Enum.uniq()
  end

  defp valid_actor?(actor), do: is_binary(actor) and String.trim(actor) != ""

  defp valid_purpose?(nil), do: true
  defp valid_purpose?(p) when is_binary(p), do: byte_size(p) <= @max_purpose_bytes
  defp valid_purpose?(_), do: false

  defp normalize_purpose(p) when is_binary(p) do
    case String.trim(p) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_purpose(_), do: nil

  defp lease_expired?(%{leader: nil}, _at), do: true

  defp lease_expired?(%{leader_expires_at: nil}, _at), do: false

  defp lease_expired?(%{leader_expires_at: expires}, at) do
    case {parse(expires), parse(at)} do
      {{:ok, e}, {:ok, now}} -> DateTime.compare(now, e) != :lt
      _ -> false
    end
  end

  defp days_since(from, to) do
    case {parse(from), parse(to)} do
      {{:ok, f}, {:ok, t}} -> DateTime.diff(t, f, :second) / 86_400
      _ -> 0
    end
  end

  defp shift_days(at, days) do
    case parse(at) do
      {:ok, dt} -> dt |> DateTime.add(round(days * 86_400), :second) |> DateTime.to_iso8601()
      _ -> nil
    end
  end

  defp parse(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> {:ok, dt}
      _ -> :error
    end
  end

  defp parse(%DateTime{} = dt), do: {:ok, dt}
  defp parse(_), do: :error

  defp to_iso(nil), do: now()
  defp to_iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp to_iso(value) when is_binary(value), do: value
  defp to_iso(_), do: now()

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()

  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:crane, :groups_enabled, false) == true

  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @spec scope_kinds() :: [scope_kind()]
  def scope_kinds, do: @scope_kinds

  defp group_cap(opts),
    do:
      Keyword.get(opts, :group_cap) || Application.get_env(:crane, :group_cap, @default_group_cap)

  defp actor_group_cap(opts) do
    Keyword.get(opts, :actor_group_cap) ||
      Application.get_env(:crane, :actor_group_cap, @default_actor_group_cap)
  end

  defp decay_days(opts) do
    Keyword.get(opts, :decay_days) ||
      Application.get_env(:crane, :group_decay_days, @default_decay_days)
  end

  defp leader_term_days(opts) do
    Keyword.get(opts, :term_days) ||
      Application.get_env(:crane, :group_leader_term_days, @default_leader_term_days)
  end
end
