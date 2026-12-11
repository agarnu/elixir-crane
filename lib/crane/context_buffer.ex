# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ContextBuffer do
  @moduledoc """
  Holds per-job conversation context for the reasoning loop: ordered turns (role, content,
  timestamp, meta) in a named public ETS table, with job metadata and compaction summaries in
  GenServer state. Content and metadata are sanitized before storage, with an inspect-form
  fallback if sanitizing fails. When a job reaches 256 turns, the oldest 50 non-plan turns are
  cut: written as a chunk to ContextHistory, extracted and checkpointed by Compaction, and
  recorded as a compaction pointer in the EventLog. The formatted checkpoint becomes the job's
  summary, which get/1 prepends. Plan turns are never cut.
  - push/4 casts a turn onto a job's context.
  - get/1 returns the job's turns in order, with any summary first.
  - snapshot/2 logs the context to the EventLog, writes raw turns to ContextHistory, and
    optionally clears the job.
  - register_job/2, merge_job_meta/2, and get_job_meta/1 manage job metadata.
  - clear/1 removes a job's turns, summary, and metadata.
  """

  use GenServer
  require Logger

  alias Crane.{EventLog, ContextHistory, Compaction}

  @table :crane_context
  @hot_limit 256
  @cut_size 50

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec push(String.t(), String.t(), term(), map()) :: :ok
  def push(job_id, role, content, meta \\ %{}) do
    GenServer.cast(__MODULE__, {:push, job_id, role, json_safe(content), json_safe(meta)})
  end

  defp json_safe(term) do
    Crane.JsonSafe.sanitize(term)
  rescue
    e ->
      Logger.warning(
        "[ctx_buffer] sanitize failed (#{Exception.message(e)}) — storing inspect form"
      )

      inspect(term, limit: 200, printable_limit: 4000)
  end

  @spec get(String.t()) :: [%{role: String.t(), content: term(), at: String.t(), meta: map()}]
  def get(job_id) do
    summary = GenServer.call(__MODULE__, {:get_summary, job_id})

    turns =
      case :ets.lookup(@table, job_id) do
        [{^job_id, turns}] -> Enum.reverse(turns)
        [] -> []
      end

    if summary do
      [%{role: "context_summary", content: summary, at: nil, meta: %{}} | turns]
    else
      turns
    end
  end

  @spec size(String.t()) :: non_neg_integer()
  def size(job_id) do
    case :ets.lookup(@table, job_id) do
      [{^job_id, turns}] -> length(turns)
      [] -> 0
    end
  end

  @spec clear(String.t()) :: :ok
  def clear(job_id) do
    GenServer.cast(__MODULE__, {:clear, job_id})
    :ok
  end

  @spec snapshot(String.t(), boolean()) :: :ok
  def snapshot(job_id, clear? \\ false) do
    turns = get(job_id)
    EventLog.append("job:#{job_id}", "context_snapshot", %{turns: length(turns), context: turns})
    raw_turns = :ets.lookup(@table, job_id) |> Enum.flat_map(fn {_, ts} -> ts end)
    if raw_turns != [], do: ContextHistory.write_chunk(job_id, raw_turns)
    if clear?, do: clear(job_id)
    :ok
  end

  @spec register_job(String.t(), map()) :: :ok
  def register_job(job_id, metadata) do
    GenServer.cast(__MODULE__, {:register_job, job_id, metadata})
  end

  @spec get_job_meta(String.t()) :: map()
  def get_job_meta(job_id) do
    GenServer.call(__MODULE__, {:get_job_meta, job_id})
  end

  @spec merge_job_meta(String.t(), map()) :: :ok
  def merge_job_meta(job_id, metadata) when is_map(metadata) do
    GenServer.cast(__MODULE__, {:merge_job_meta, job_id, metadata})
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{summaries: %{}, job_meta: %{}}}
  end

  @impl true
  def handle_cast({:register_job, job_id, metadata}, state) do
    job_meta = Map.put(state.job_meta, job_id, metadata)
    {:noreply, %{state | job_meta: job_meta}}
  end

  @impl true
  def handle_cast({:merge_job_meta, job_id, metadata}, state) do
    job_meta = Map.update(state.job_meta, job_id, metadata, &Map.merge(&1, metadata))
    {:noreply, %{state | job_meta: job_meta}}
  end

  @impl true
  def handle_cast({:push, job_id, role, content, meta}, state) do
    turn = %{
      role: role,
      content: content,
      at: DateTime.to_iso8601(DateTime.utc_now()),
      meta: Map.merge(%{step: nil, tool_name: nil, failure_class: nil, recovered: false}, meta)
    }

    state =
      if meta[:step] do
        job_meta =
          Map.update(state.job_meta, job_id, %{step: meta[:step]}, fn m ->
            Map.put(m, :step, meta[:step])
          end)

        %{state | job_meta: job_meta}
      else
        state
      end

    existing =
      case :ets.lookup(@table, job_id) do
        [{^job_id, turns}] -> turns
        [] -> []
      end

    {new_existing, new_state} =
      if length(existing) >= @hot_limit do
        {plans, non_plans} =
          Enum.split_with(Enum.reverse(existing), fn t ->
            Map.get(t, :role) == "plan"
          end)

        {to_cut, to_keep} = Enum.split(non_plans, @cut_size)
        payload = Map.get(state.job_meta, job_id, %{})
        summary = do_cut(job_id, to_cut, payload)
        summaries = Map.put(state.summaries, job_id, summary)
        {Enum.reverse(plans ++ to_keep), %{state | summaries: summaries}}
      else
        {existing, state}
      end

    :ets.insert(@table, {job_id, [turn | new_existing]})
    {:noreply, new_state}
  end

  @impl true
  def handle_cast({:clear, job_id}, state) do
    :ets.delete(@table, job_id)
    summaries = Map.delete(state.summaries, job_id)
    job_meta = Map.delete(state.job_meta, job_id)
    {:noreply, %{state | summaries: summaries, job_meta: job_meta}}
  end

  @impl true
  def handle_call({:get_summary, job_id}, _from, state) do
    {:reply, Map.get(state.summaries, job_id), state}
  end

  @impl true
  def handle_call({:get_job_meta, job_id}, _from, state) do
    {:reply, Map.get(state.job_meta, job_id, %{}), state}
  end

  defp do_cut(job_id, turns_to_evict, payload) do
    case ContextHistory.write_chunk(job_id, turns_to_evict) do
      {:ok, chunk_id} ->
        n = length(turns_to_evict)
        Logger.info("[ctx_buf] #{job_id} cut #{n} turns → Layer 2 (#{chunk_id})")
        extraction = Compaction.extract(job_id, turns_to_evict, chunk_id: chunk_id)
        checkpoint = Compaction.build_checkpoint(job_id, payload, extraction)
        write_transactive_pointer(job_id, checkpoint)
        Compaction.format_checkpoint(checkpoint)

      {:error, reason} ->
        Logger.warning("[ctx_buf] #{job_id} Layer 2 write failed: #{inspect(reason)}")
        nil
    end
  end

  defp write_transactive_pointer(job_id, checkpoint) do
    EventLog.append("transactive:#{job_id}", "compaction_pointer", %{
      actor_id: checkpoint.actor_id,
      goal: checkpoint.current_goal,
      step: checkpoint.step,
      compacted_at: checkpoint.compacted_at,
      tools_used: checkpoint.tools_used,
      open_loops: checkpoint.open_loops,
      context_holders: checkpoint.active_collaborators,
      retrieval_hooks: checkpoint.retrieval_hooks
    })
  end
end
