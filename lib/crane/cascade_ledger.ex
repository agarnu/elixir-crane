# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CascadeLedger do
  @moduledoc """
  Tracks spawn, fork, and descendant activity per causal root so the system can detect
  cascading or degenerate job patterns. It runs as a GenServer holding in-memory state for
  recent spawns grouped by a hash of the goal text, per-root descendant counts, root fork
  timestamps, and reanimation counts per record. Detection results are emitted as events to an
  injectable event log and forwarded as signals to an injectable guard, and state is pruned on
  a sliding time window.
  - check_spawn/3 returns :ok or {:degenerate, info} when repeated failed goals cross a
    per-root or global threshold.
  - record_spawn/4 and note_outcome/4 track spawned jobs and whether they completed.
  - note_descendant/2 and declare_expectation/3 count descendants against an expected width
    and emit events when they cross 1.5x or 2x.
  - note_fork/2, note_merge_accepted/2, and reanimation_count/2 track reanimations per record,
    rebuilt from the fork stream at startup.
  - Thresholds and limits are read from application config keys such as
    :cascade_spawn_threshold, :cascade_window_ms, and :phase_fork_reanimation_limit, with
    built-in defaults.
  """

  use GenServer

  use Crane.Introspectable,
    name: "cascade_ledger",
    summary: "spawn/fork accounting per causal root — the cascade-detection input",
    via: :status

  require Logger

  @stream "cascade:ledger"
  @fork_stream "fork:ledger"

  @window_ms 15 * 60_000
  @spawn_threshold 3
  @spawn_threshold_global 8
  @expected_descendants 12
  @reanimation_limit 2
  @root_fork_limit 4
  @root_ttl_ms 6 * 3_600_000
  @replay_limit 400
  @stopwords ~w(the a an and or of to for with on in at by from into is are
                was be been being this that these those it its as if then
                will would should can could may might must do does did not
                using use)

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec check_spawn(String.t(), String.t() | nil) :: :ok | {:degenerate, map()}
  def check_spawn(server \\ __MODULE__, goal, correlation_root)

  def check_spawn(server, goal, correlation_root) when is_binary(goal) do
    GenServer.call(server, {:check_spawn, goal, correlation_root}, 2_000)
  catch
    :exit, _ -> :ok
  end

  def check_spawn(_server, _goal, _root), do: :ok

  def record_spawn(server \\ __MODULE__, goal, correlation_root, job_id) do
    GenServer.cast(server, {:record_spawn, goal, correlation_root, job_id, now_ms()})
    :ok
  end

  def note_outcome(server \\ __MODULE__, job_id, completed?, result) do
    GenServer.cast(server, {:note_outcome, job_id, completed?, snippet(result)})
    :ok
  end

  def note_descendant(server \\ __MODULE__, correlation_root)

  def note_descendant(server, correlation_root) when is_binary(correlation_root) do
    GenServer.cast(server, {:note_descendant, correlation_root, now_ms()})
    :ok
  end

  def note_descendant(_server, _), do: :ok

  def declare_expectation(server \\ __MODULE__, correlation_root, width)

  def declare_expectation(server, correlation_root, width)
      when is_binary(correlation_root) and is_integer(width) and width > 0 do
    GenServer.cast(server, {:declare_expectation, correlation_root, width, now_ms()})
    :ok
  end

  def declare_expectation(_server, _, _), do: :ok

  def note_fork(server \\ __MODULE__, record_id) when is_binary(record_id) do
    GenServer.cast(server, {:note_fork, record_id})
    :ok
  end

  def note_merge_accepted(server \\ __MODULE__, record_id) when is_binary(record_id) do
    GenServer.cast(server, {:note_merge_accepted, record_id})
    :ok
  end

  @spec reanimation_count(String.t()) :: non_neg_integer()
  def reanimation_count(server \\ __MODULE__, record_id) do
    GenServer.call(server, {:reanimation_count, record_id}, 2_000)
  catch
    :exit, reason ->
      Crane.FailSoft.record("cascade_ledger.reanimation_count", {:exit, reason})
      0
  end

  @spec wip_lineage_key(term(), term()) :: String.t()
  def wip_lineage_key(scope, actor), do: "wip-lineage:#{scope}:#{actor}"

  @spec root_fork_count(String.t()) :: non_neg_integer()
  def root_fork_count(server \\ __MODULE__, root) when is_binary(root) do
    GenServer.call(server, {:root_fork_count, root}, 2_000)
  catch
    :exit, reason ->
      Crane.FailSoft.record("cascade_ledger.root_fork_count", {:exit, reason})
      0
  end

  @spec note_root_fork(String.t()) :: :ok
  def note_root_fork(server \\ __MODULE__, root) when is_binary(root) do
    GenServer.cast(server, {:note_root_fork, root, now_ms()})
    :ok
  end

  def root_fork_limit do
    Application.get_env(:crane, :phase_fork_root_limit, @root_fork_limit)
  end

  def reanimation_limit do
    Application.get_env(:crane, :phase_fork_reanimation_limit, @reanimation_limit)
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @doc false
  def goal_hash(goal) when is_binary(goal) do
    goal
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s]/u, " ")
    |> String.split()
    |> Enum.reject(&(&1 in @stopwords or byte_size(&1) <= 2))
    |> Enum.frequencies()
    |> :erlang.phash2()
  end

  @impl true
  def init(opts) do
    state = %{
      emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
      guard: Keyword.get(opts, :guard, &default_guard_signal/2),
      spawns: %{},
      by_job: %{},
      descendants: %{},
      reanimations: replay_reanimations(Keyword.get(opts, :replay, &Crane.EventLog.recent/2))
    }

    {:ok, state}
  end

  defp replay_reanimations(reader) when is_function(reader, 2) do
    reader.(@fork_stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.reduce(%{}, fn e, acc ->
      payload = Map.get(e, :payload) || %{}
      rid = payload["record_id"] || payload[:record_id]

      case {Map.get(e, :type), rid} do
        {"fork", rid} when is_binary(rid) -> Map.update(acc, rid, 1, &(&1 + 1))
        {"merge_accepted", rid} when is_binary(rid) -> Map.put(acc, rid, 0)
        _ -> acc
      end
    end)
  rescue
    e ->
      Logger.warning(
        "[cascade_ledger] fork:ledger replay failed (starting at zero): #{Exception.message(e)}"
      )

      %{}
  end

  defp replay_reanimations(_), do: %{}

  @impl true
  def handle_call({:check_spawn, goal, root}, _from, state) do
    state = prune(state, now_ms())
    hash = goal_hash(goal)
    entries = Map.get(state.spawns, hash, [])

    failed = Enum.filter(entries, &(&1.completed == false))
    failed_here = Enum.filter(failed, &(&1.root == root))
    completed_here = Enum.any?(entries, &(&1.completed == true and &1.root == root))
    completed_any = Enum.any?(entries, &(&1.completed == true))

    verdict =
      cond do
        length(failed_here) >= spawn_threshold() and not completed_here ->
          {:degenerate, degenerate_info(:root, failed_here)}

        length(failed) >= spawn_threshold_global() and not completed_any ->
          {:degenerate, degenerate_info(:global, failed)}

        true ->
          :ok
      end

    with {:degenerate, info} <- verdict do
      emit(state, "cascade_degenerate", %{
        scope: info.scope,
        correlation_root: root,
        goal: String.slice(goal, 0, 200),
        prior_count: info.count,
        prior_jobs: Enum.map(info.priors, & &1.job_id)
      })

      signal(state, :degenerate_spawns, %{root: root})
    end

    {:reply, verdict, state}
  end

  def handle_call({:reanimation_count, record_id}, _from, state) do
    {:reply, Map.get(state.reanimations, record_id, 0), state}
  end

  def handle_call({:root_fork_count, root}, _from, state) do
    cutoff = now_ms() - window_ms()
    count = state |> Map.get(:root_forks, %{}) |> Map.get(root, []) |> Enum.count(&(&1 >= cutoff))
    {:reply, count, state}
  end

  def handle_call(:status, _from, state) do
    {:reply,
     %{
       tracked_goals: map_size(state.spawns),
       tracked_roots: map_size(state.descendants),
       reanimations: state.reanimations,
       descendants: Map.new(state.descendants, fn {r, d} -> {r, d.count} end)
     }, state}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok,
     %{state | spawns: %{}, by_job: %{}, descendants: %{}, reanimations: %{}}
     |> Map.put(:root_forks, %{})}
  end

  @impl true
  def handle_cast({:note_root_fork, root, at}, state) do
    cutoff = at - window_ms()

    forks =
      state |> Map.get(:root_forks, %{}) |> Map.get(root, []) |> Enum.filter(&(&1 >= cutoff))

    emit(state, @fork_stream, "root_fork", %{correlation_root: root, count: length(forks) + 1})

    {:noreply,
     Map.put(state, :root_forks, Map.put(Map.get(state, :root_forks, %{}), root, [at | forks]))}
  end

  @impl true
  def handle_cast({:record_spawn, goal, root, job_id, at}, state) do
    state = prune(state, at)
    hash = goal_hash(goal)
    entry = %{root: root, job_id: job_id, at: at, completed: nil, result: nil}

    {:noreply,
     %{
       state
       | spawns: Map.update(state.spawns, hash, [entry], &[entry | &1]),
         by_job: Map.put(state.by_job, job_id, hash)
     }}
  end

  def handle_cast({:note_outcome, job_id, completed?, result}, state) do
    case Map.get(state.by_job, job_id) do
      nil ->
        {:noreply, state}

      hash ->
        spawns =
          Map.update(state.spawns, hash, [], fn entries ->
            Enum.map(entries, fn
              %{job_id: ^job_id} = e -> %{e | completed: completed? == true, result: result}
              e -> e
            end)
          end)

        {:noreply, %{state | spawns: spawns}}
    end
  end

  def handle_cast({:note_descendant, root, at}, state) do
    state = prune(state, at)

    record =
      state.descendants
      |> Map.get(root, %{count: 0, last_at: at, bands: MapSet.new()})
      |> Map.merge(%{last_at: at})
      |> Map.update!(:count, &(&1 + 1))

    expected = max(expected_descendants(), Map.get(record, :declared, 0))
    record = check_band(state, root, record, expected)

    {:noreply, %{state | descendants: Map.put(state.descendants, root, record)}}
  end

  def handle_cast({:declare_expectation, root, width, at}, state) do
    state = prune(state, at)

    record =
      state.descendants
      |> Map.get(root, %{count: 0, last_at: at, bands: MapSet.new()})
      |> Map.merge(%{last_at: at})

    declared = max(Map.get(record, :declared, 0), 2 * width)
    expected = max(expected_descendants(), declared)

    emit(state, "descendant_expectation_declared", %{
      correlation_root: root,
      width: width,
      expected: expected,
      count: record.count
    })

    {:noreply,
     %{
       state
       | descendants: Map.put(state.descendants, root, Map.put(record, :declared, declared))
     }}
  end

  def handle_cast({:note_fork, record_id}, state) do
    emit(state, @fork_stream, "fork", %{record_id: record_id})
    {:noreply, %{state | reanimations: Map.update(state.reanimations, record_id, 1, &(&1 + 1))}}
  end

  def handle_cast({:note_merge_accepted, record_id}, state) do
    emit(state, @fork_stream, "merge_accepted", %{record_id: record_id})
    {:noreply, %{state | reanimations: Map.put(state.reanimations, record_id, 0)}}
  end

  defp check_band(state, root, record, expected) do
    cond do
      record.count >= expected * 2 and not MapSet.member?(record.bands, :x2) ->
        emit(state, "descendant_expectation_exceeded", %{
          correlation_root: root,
          count: record.count,
          expected: expected,
          band: "2x"
        })

        signal(state, :expectation_exceeded, %{
          root: root,
          count: record.count,
          expected: expected
        })

        %{record | bands: record.bands |> MapSet.put(:x1_5) |> MapSet.put(:x2)}

      record.count >= trunc(expected * 1.5) and not MapSet.member?(record.bands, :x1_5) ->
        emit(state, "descendant_expectation_exceeded", %{
          correlation_root: root,
          count: record.count,
          expected: expected,
          band: "1.5x"
        })

        %{record | bands: MapSet.put(record.bands, :x1_5)}

      true ->
        record
    end
  end

  defp degenerate_info(scope, failed) do
    priors =
      failed
      |> Enum.take(5)
      |> Enum.map(&%{job_id: &1.job_id, result: &1.result || "(no result recorded)"})

    %{scope: scope, count: length(failed), priors: priors}
  end

  defp prune(state, now) do
    cutoff = now - window_ms()

    spawns =
      state.spawns
      |> Enum.map(fn {h, entries} -> {h, Enum.filter(entries, &(&1.at >= cutoff))} end)
      |> Enum.reject(fn {_h, entries} -> entries == [] end)
      |> Map.new()

    live_jobs = for {_h, entries} <- spawns, e <- entries, into: MapSet.new(), do: e.job_id
    by_job = Map.filter(state.by_job, fn {job_id, _} -> MapSet.member?(live_jobs, job_id) end)

    descendants =
      Map.filter(state.descendants, fn {_root, d} -> now - d.last_at <= @root_ttl_ms end)

    %{state | spawns: spawns, by_job: by_job, descendants: descendants}
  end

  defp signal(%{guard: guard}, kind, info) when is_function(guard, 2) do
    guard.(kind, info)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp signal(_state, _kind, _info), do: :ok

  defp default_guard_signal(kind, info), do: Crane.Governance.CascadeGuard.note_signal(kind, info)

  defp emit(state, type, payload), do: emit(state, @stream, type, payload)

  defp emit(%{emitter: emitter}, stream, type, payload) when is_function(emitter, 3) do
    emitter.(stream, type, payload)
    :ok
  rescue
    e ->
      Logger.warning("[cascade_ledger] emit #{type} failed: #{Exception.message(e)}")
      :ok
  end

  defp emit(_state, _stream, _type, _payload), do: :ok

  defp snippet(nil), do: nil
  defp snippet(v) when is_binary(v), do: String.slice(v, 0, 300)
  defp snippet(v), do: v |> inspect() |> String.slice(0, 300)

  defp spawn_threshold,
    do: Application.get_env(:crane, :cascade_spawn_threshold, @spawn_threshold)

  defp spawn_threshold_global,
    do: Application.get_env(:crane, :cascade_spawn_threshold_global, @spawn_threshold_global)

  defp window_ms, do: Application.get_env(:crane, :cascade_window_ms, @window_ms)

  defp expected_descendants,
    do: Application.get_env(:crane, :expected_descendants_default, @expected_descendants)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
