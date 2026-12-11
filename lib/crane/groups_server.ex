# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.GroupsServer do
  @moduledoc """
  Holds the in-memory state of governance groups in a single GenServer and serves calls that
  form, join, leave, dissolve, rescope, and formalize groups, along with leadership changes
  and lookups of groups, leaders, and assignment authority. Each mutating call runs the Groups
  core against the current state and passes the resulting events to a configurable emitter on
  the governance:groups stream. On startup it rebuilds state by replaying up to 2,000 recent
  events from a reader function, falling back to empty state if replay fails. It also runs a
  periodic decay sweep, and member_ids/1 resolves a group descriptor to its member list.
  - form/3, join/4, leave/4: create groups and change membership
  - elect_leader/4, rebuke_leader/3, open_leadership/3: manage leadership
  - dissolve/3, dissolve_for_plane/3: end groups, including those tied to a plane
  - sweep/2, config :group_sweep_interval_ms: periodic decay transitions
  """

  use GenServer
  require Logger

  alias Crane.Groups

  @stream "governance:groups"
  @replay_limit 2_000
  @default_sweep_interval_ms :timer.hours(1)

  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def form(server \\ __MODULE__, id, attrs), do: GenServer.call(server, {:form, id, attrs})

  def join(server \\ __MODULE__, id, actor, opts \\ []),
    do: GenServer.call(server, {:join, id, actor, opts})

  def leave(server \\ __MODULE__, id, actor, opts \\ []),
    do: GenServer.call(server, {:leave, id, actor, opts})

  def open_leadership(server \\ __MODULE__, id, opts \\ []),
    do: GenServer.call(server, {:open_leadership, id, opts})

  def revert_leadership(server \\ __MODULE__, id, opts \\ []),
    do: GenServer.call(server, {:revert_leadership, id, opts})

  def elect_leader(server \\ __MODULE__, id, leader, opts \\ []),
    do: GenServer.call(server, {:elect_leader, id, leader, opts})

  def rebuke_leader(server \\ __MODULE__, id, opts \\ []),
    do: GenServer.call(server, {:rebuke_leader, id, opts})

  def dissolve(server \\ __MODULE__, id, opts \\ []),
    do: GenServer.call(server, {:dissolve, id, opts})

  def dissolve_for_plane(server \\ __MODULE__, plane_id, opts \\ []),
    do: GenServer.call(server, {:dissolve_for_plane, plane_id, opts})

  def rescope(server \\ __MODULE__, id, plane_id, opts \\ []),
    do: GenServer.call(server, {:rescope, id, plane_id, opts})

  def formalize(server \\ __MODULE__, id, plane_ref, opts \\ []),
    do: GenServer.call(server, {:formalize, id, plane_ref, opts})

  def note_activity(server \\ __MODULE__, id, opts \\ []),
    do: GenServer.cast(server, {:note_activity, id, opts})

  def get(server \\ __MODULE__, id), do: GenServer.call(server, {:get, id})

  def list(server \\ __MODULE__, opts \\ []), do: GenServer.call(server, {:list, opts})

  def groups_of(server \\ __MODULE__, actor), do: GenServer.call(server, {:groups_of, actor})

  def leader_of(server \\ __MODULE__, id), do: GenServer.call(server, {:leader_of, id})

  def assignment_authority(server \\ __MODULE__, assigner, assignee, opts \\ []),
    do: GenServer.call(server, {:assignment_authority, assigner, assignee, opts})

  def sweep(server \\ __MODULE__, opts \\ []), do: GenServer.call(server, {:sweep, opts})

  @spec member_ids(map()) :: {:ok, [String.t()]} | {:error, term()}
  def member_ids(%{"group" => group_id}) when is_binary(group_id) do
    case get(group_id) do
      nil -> {:error, {:unknown_group, group_id}}
      group -> {:ok, group.members}
    end
  rescue
    e -> {:error, {:groups_unavailable, Exception.message(e)}}
  catch
    :exit, _ -> {:error, :groups_unavailable}
  end

  def member_ids(_descriptor), do: {:error, :no_group_in_descriptor}

  @impl true
  def init(opts) do
    state = %{
      groups: replay(Keyword.get(opts, :replay)),
      emitter: Keyword.get(opts, :emitter, fn _stream, _type, _payload -> :ok end),
      sweep_interval: Keyword.get(opts, :sweep_interval_ms, sweep_interval())
    }

    schedule_sweep(state)
    {:ok, state}
  end

  @impl true
  def handle_call({:form, id, attrs}, _from, state),
    do: run_core(state, &Groups.form(&1, id, attrs))

  def handle_call({:join, id, actor, opts}, _from, state),
    do: run_core(state, &Groups.join(&1, id, actor, opts))

  def handle_call({:leave, id, actor, opts}, _from, state),
    do: run_core(state, &Groups.leave(&1, id, actor, opts))

  def handle_call({:open_leadership, id, opts}, _from, state),
    do: run_core(state, &Groups.open_leadership(&1, id, opts))

  def handle_call({:revert_leadership, id, opts}, _from, state),
    do: run_core(state, &Groups.revert_leadership(&1, id, opts))

  def handle_call({:elect_leader, id, leader, opts}, _from, state),
    do: run_core(state, &Groups.elect_leader(&1, id, leader, opts))

  def handle_call({:rebuke_leader, id, opts}, _from, state),
    do: run_core(state, &Groups.rebuke_leader(&1, id, opts))

  def handle_call({:dissolve, id, opts}, _from, state),
    do: run_core(state, &Groups.dissolve(&1, id, opts))

  def handle_call({:dissolve_for_plane, plane_id, opts}, _from, state) do
    live_planes = Keyword.get(opts, :live_planes, [])

    %{subsumed: subsumed, spared: spared} =
      Groups.affected_by_plane(state.groups, plane_id, live_planes)

    {groups, events} = Groups.dissolve_for_plane(state.groups, plane_id, opts)
    emit_all(state, events)

    if subsumed != [] or spared != [] do
      Logger.info(
        "[groups] plane #{plane_id} dissolved: reaped #{length(subsumed)} subsumed " <>
          "group(s), spared #{length(spared)} cross-plane group(s) for a rescope vote"
      )
    end

    reply = %{
      dissolved: Enum.map(subsumed, &%{id: &1.id, members: &1.members}),
      spared:
        Enum.map(spared, fn grp ->
          %{
            id: grp.id,
            members: grp.members,
            remaining_live_planes: Enum.filter(grp.planes -- [plane_id], &(&1 in live_planes))
          }
        end)
    }

    {:reply, {:ok, reply}, %{state | groups: groups}}
  end

  def handle_call({:rescope, id, plane_id, opts}, _from, state),
    do: run_core(state, &Groups.rescope(&1, id, plane_id, opts))

  def handle_call({:formalize, id, plane_ref, opts}, _from, state),
    do: run_core(state, &Groups.formalize(&1, id, plane_ref, opts))

  def handle_call({:get, id}, _from, state), do: {:reply, Groups.get(state.groups, id), state}

  def handle_call({:list, opts}, _from, state),
    do: {:reply, Groups.list(state.groups, opts), state}

  def handle_call({:groups_of, actor}, _from, state),
    do: {:reply, Groups.groups_of(state.groups, actor), state}

  def handle_call({:leader_of, id}, _from, state),
    do: {:reply, Groups.leader_of(state.groups, id), state}

  def handle_call({:assignment_authority, assigner, assignee, opts}, _from, state),
    do: {:reply, Groups.assignment_authority(state.groups, assigner, assignee, opts), state}

  def handle_call({:sweep, opts}, _from, state) do
    {groups, events} = Groups.sweep(state.groups, opts)
    emit_all(state, events)
    {:reply, {:ok, length(events)}, %{state | groups: groups}}
  end

  @impl true
  def handle_cast({:note_activity, id, opts}, state),
    do: {:noreply, %{state | groups: Groups.note_activity(state.groups, id, opts)}}

  @impl true
  def handle_info(:sweep, state) do
    {groups, events} = Groups.sweep(state.groups)
    emit_all(state, events)

    if events != [] do
      Logger.info("[groups] decay sweep: #{length(events)} transition(s)")
    end

    schedule_sweep(state)
    {:noreply, %{state | groups: groups}}
  rescue
    e ->
      Logger.warning("[groups] sweep failed (non-fatal): #{Exception.message(e)}")
      schedule_sweep(state)
      {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp run_core(state, op) do
    case op.(state.groups) do
      {:ok, groups, events} ->
        emit_all(state, events)
        {:reply, :ok, %{state | groups: groups}}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  defp emit_all(state, events) do
    Enum.each(events, fn {type, payload} ->
      try do
        state.emitter.(@stream, type, payload)
      rescue
        e -> Logger.warning("[groups] emit failed (non-fatal): #{Exception.message(e)}")
      end
    end)
  end

  defp schedule_sweep(%{sweep_interval: interval}) when is_integer(interval) and interval > 0,
    do: Process.send_after(self(), :sweep, interval)

  defp schedule_sweep(_state), do: :ok

  defp sweep_interval,
    do: Application.get_env(:crane, :group_sweep_interval_ms, @default_sweep_interval_ms)

  defp replay(nil), do: Groups.new()

  defp replay(reader) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.map(fn e -> {Map.get(e, :type), Map.get(e, :payload) || %{}, Map.get(e, :at)} end)
    |> Groups.from_events()
  rescue
    e ->
      Logger.error(
        "[groups] replay from #{@stream} failed (starting without it): #{Exception.message(e)}"
      )

      Groups.new()
  end
end
