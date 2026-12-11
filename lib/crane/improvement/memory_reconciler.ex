# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.MemoryReconciler do
  @moduledoc """
  Periodically reconciles the stored memory of the system: reflexion trajectories (backfilling
  principle ids, merging exact duplicates, superseding overcome blocks) and actor notebooks
  (deduplicating lessons). Each pass also runs self-knowledge drift and notebook staleness
  checks, appends a memory_reconciled event to the improvement:memory event stream, and logs a
  summary. In observe mode it only reports what would change, and in off mode it schedules no
  passes. The GenServer schedules runs from a configured interval and can record a build
  baseline shortly after start.
  - run_now/0 runs a pass immediately and returns its payload.
  - last_run_at/0 returns when the most recent pass ran.
  - mode/0 reads the memory_reconciler_mode setting, defaulting to enact.
  - preview/0 counts what a pass would supersede, without changing stored data.
  """

  use GenServer
  require Logger

  alias Crane.{ActorNotebook, EventLog, TrajectoryExtractor}
  alias Crane.Improvement.{NotebookStaleness, SelfKnowledgeDrift}

  @stream "improvement:memory"
  @first_run_delay_ms :timer.minutes(20)
  @build_record_delay_ms :timer.minutes(2)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec run_now() :: map()
  def run_now, do: GenServer.call(__MODULE__, :run_now, :timer.seconds(60))

  def last_run_at, do: GenServer.call(__MODULE__, :last_run_at)

  @spec mode() :: :enact | :observe | :off
  def mode do
    case Application.get_env(:crane, :memory_reconciler_mode, :enact) do
      m when m in [:enact, :observe, :off] -> m
      _ -> :enact
    end
  end

  @spec preview() :: map()
  def preview do
    all = safe(fn -> TrajectoryExtractor.list_all() end, [])

    dup_rows =
      all
      |> Enum.group_by(&Map.get(&1, "principle"))
      |> Map.values()
      |> Enum.map(&(length(&1) - 1))
      |> Enum.sum()

    overcome_rows =
      all
      |> Enum.filter(&(TrajectoryExtractor.goal_snippet(&1) not in [nil, ""]))
      |> Enum.group_by(fn r -> {TrajectoryExtractor.goal_snippet(r), r["actor_id"]} end)
      |> Map.values()
      |> Enum.map(fn rows ->
        sorted = Enum.sort_by(rows, & &1["extracted_at"])

        case sorted |> Enum.filter(&(&1["outcome"] == "success")) |> List.last() do
          nil ->
            0

          winner ->
            Enum.count(sorted, fn r ->
              r["outcome"] in ~w(blocked partial unverified salvaged halted failure) and
                r["extracted_at"] < winner["extracted_at"]
            end)
        end
      end)
      |> Enum.sum()

    notebooks =
      ActorNotebook.actors_with_notebooks()
      |> Map.new(fn actor ->
        n =
          actor
          |> ActorNotebook.entries()
          |> Enum.filter(&(&1["kind"] in ["lesson", "solution"] and &1["status"] == "open"))
          |> Enum.group_by(fn e -> {e["kind"], ActorNotebook.text_key(e["text"] || "")} end)
          |> Map.values()
          |> Enum.map(&(length(&1) - 1))
          |> Enum.sum()

        {actor, n}
      end)
      |> Enum.reject(fn {_a, n} -> n == 0 end)
      |> Map.new()

    %{
      reflexion: %{duplicate_rows: dup_rows, overcome_rows: overcome_rows},
      notebooks: notebooks,
      store: store_shape(all)
    }
  end

  @impl true
  def init(opts) do
    interval_hours =
      Keyword.get(
        opts,
        :interval_hours,
        Application.get_env(:crane, :memory_reconciler_interval_hours, 24)
      )

    state = %{last_run_at: replay_last_run(), interval_ms: interval_hours * 3_600_000}

    if mode() != :off, do: schedule(state)

    if Keyword.get(
         opts,
         :record_build,
         Application.get_env(:crane, :self_knowledge_record_build, true)
       ),
       do: Process.send_after(self(), :record_build, @build_record_delay_ms)

    Logger.info(
      "[memory_reconciler] started (mode #{mode()}), last run: #{inspect(state.last_run_at)}"
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    state =
      if mode() == :off,
        do: state,
        else: %{state | last_run_at: DateTime.utc_now()} |> tap(fn _ -> do_run() end)

    if mode() != :off, do: schedule(state)
    {:noreply, state}
  end

  def handle_info(:record_build, state) do
    build = safe(fn -> SelfKnowledgeDrift.record_build() end, %{})
    if build["any_change"] or build["baseline"], do: safe(fn -> SelfKnowledgeDrift.run() end, %{})
    {:noreply, state}
  end

  @impl true
  def handle_call(:run_now, _from, state) do
    {:reply, do_run(), %{state | last_run_at: DateTime.utc_now()}}
  end

  def handle_call(:last_run_at, _from, state), do: {:reply, state.last_run_at, state}

  @doc false
  def do_run do
    started = System.monotonic_time(:millisecond)
    mode = mode()

    payload =
      case mode do
        :enact ->
          {:ok, backfilled} =
            safe(fn -> TrajectoryExtractor.backfill_principle_ids() end, {:ok, 0})

          {:ok, dups} =
            safe(
              fn -> TrajectoryExtractor.merge_exact_duplicates("memory_reconciler") end,
              {:ok, %{groups: 0, superseded: 0, error: true}}
            )

          {:ok, overcome} =
            safe(
              fn -> TrajectoryExtractor.supersede_overcome_blocks("memory_reconciler") end,
              {:ok, %{groups: 0, superseded: 0, error: true}}
            )

          notebooks =
            ActorNotebook.actors_with_notebooks()
            |> Map.new(fn actor ->
              {:ok, %{superseded: n}} =
                safe(
                  fn -> ActorNotebook.dedupe_lessons(actor, "memory_reconciler") end,
                  {:ok, %{superseded: 0}}
                )

              {actor, n}
            end)
            |> Enum.reject(fn {_a, n} -> n == 0 end)
            |> Map.new()

          %{
            "mode" => "enact",
            "reflexion" => %{
              "ids_backfilled" => backfilled,
              "duplicate_groups" => dups.groups,
              "duplicates_superseded" => dups.superseded,
              "overcome_groups" => overcome.groups,
              "overcome_superseded" => overcome.superseded
            },
            "notebooks" => notebooks,
            "store" =>
              safe(fn -> TrajectoryExtractor.list_all() end, []) |> store_shape() |> stringify()
          }

        _ ->
          would = preview()

          %{
            "mode" => to_string(mode),
            "would" => %{
              "duplicates_superseded" => would.reflexion.duplicate_rows,
              "overcome_superseded" => would.reflexion.overcome_rows,
              "notebooks" => would.notebooks
            },
            "store" => stringify(would.store)
          }
      end
      |> Map.put("duration_ms", System.monotonic_time(:millisecond) - started)

    drift = safe(fn -> SelfKnowledgeDrift.run() end, %{"mode" => "error"})

    payload =
      Map.put(
        payload,
        "self_knowledge",
        Map.take(drift, ["mode", "findings", "by_kind", "annotated", "topics"])
      )

    staleness = safe(fn -> NotebookStaleness.run() end, %{"mode" => "error"})

    payload =
      Map.put(
        payload,
        "notebook_staleness",
        Map.take(staleness, [
          "mode",
          "reads_error",
          "candidates",
          "deferred",
          "queued",
          "expired",
          "would_queue",
          "would_expire"
        ])
      )

    safe(fn -> EventLog.append(@stream, "memory_reconciled", payload) end, :ok)

    Logger.info(
      "[memory_reconciler] #{payload["mode"]}: #{inspect(Map.drop(payload, ["store"]))}"
    )

    payload
  rescue
    e ->
      Logger.warning("[memory_reconciler] pass failed: #{Exception.message(e)}")
      %{"mode" => "error", "error" => Exception.message(e)}
  end

  defp store_shape(all) do
    %{
      active: length(all),
      retracted: safe(fn -> length(TrajectoryExtractor.list_retracted()) end, 0),
      quoting: Enum.count(all, &TrajectoryExtractor.quotes_report?(Map.get(&1, "principle"))),
      never_used: Enum.count(all, &((Map.get(&1, "use_count") || 0) == 0))
    }
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)

  defp replay_last_run do
    case EventLog.recent(@stream, 1) do
      [%{at: at} | _] -> at
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp schedule(%{last_run_at: nil}), do: Process.send_after(self(), :run, @first_run_delay_ms)

  defp schedule(%{last_run_at: last, interval_ms: interval}) do
    elapsed = DateTime.diff(DateTime.utc_now(), last, :millisecond)
    Process.send_after(self(), :run, max(interval - elapsed, :timer.minutes(1)))
  end

  defp safe(fun, default) do
    fun.()
  rescue
    e ->
      Logger.warning("[memory_reconciler] step failed: #{Exception.message(e)}")
      default
  catch
    :exit, reason ->
      Logger.warning("[memory_reconciler] step exited: #{inspect(reason)}")
      default
  end
end
