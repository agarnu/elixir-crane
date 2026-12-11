# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Scheduler do
  @moduledoc """
  Runs periodic audit requests for the auditor. On each tick it checks the event store's last
  audit_opened record to decide whether a docket review or a general functioning review is
  due, then sends the request through the configured request function. A docket review is
  skipped when no docket items are pending, and an unreadable store means nothing runs.
  Reviews can also be triggered immediately, and the module records the last run and due-check
  results for status reporting.
  - run_now/2 triggers a docket or functioning review immediately.
  - status/1 returns the enabled flag, last run times, last due checks and intervals.
  - Config keys: :auditor_scheduler, :auditor_scheduler_tick_ms,
    :auditor_scheduler_initial_delay_ms, :auditor_docket_review_every_ms,
    :auditor_functioning_review_every_ms.
  """

  use GenServer
  require Logger

  @default_docket_ms 24 * 60 * 60_000
  @default_functioning_ms 7 * 24 * 60 * 60_000
  @default_initial_ms 60 * 60_000

  def start_link(opts \\ []) do
    case Keyword.pop(opts, :name, __MODULE__) do
      {nil, opts} -> GenServer.start_link(__MODULE__, opts)
      {name, opts} -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  def run_now(server \\ __MODULE__, kind) when kind in [:docket_review, :general_functioning] do
    GenServer.call(server, {:run_now, kind})
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  @impl true
  def init(opts) do
    enabled = Keyword.get(opts, :enabled, Application.get_env(:crane, :auditor_scheduler, true))

    state = %{
      enabled: enabled,
      request_fn: Keyword.get(opts, :request_fn, &Crane.Auditor.request/2),
      pending_fn: Keyword.get(opts, :pending_fn, &Crane.Auditor.Docket.pending/0),
      tick_ms:
        Keyword.get(
          opts,
          :tick_ms,
          Application.get_env(:crane, :auditor_scheduler_tick_ms, 60 * 60_000)
        ),
      docket_every:
        Keyword.get(
          opts,
          :docket_every_ms,
          Application.get_env(:crane, :auditor_docket_review_every_ms, @default_docket_ms)
        ),
      functioning_every:
        Keyword.get(
          opts,
          :functioning_every_ms,
          Application.get_env(
            :crane,
            :auditor_functioning_review_every_ms,
            @default_functioning_ms
          )
        ),
      due_fn: Keyword.get(opts, :due_fn, &store_due/2),
      last_docket: nil,
      last_functioning: nil,
      last_due: %{},
      timer: nil
    }

    state =
      if enabled do
        initial =
          Keyword.get(
            opts,
            :initial_delay_ms,
            Application.get_env(:crane, :auditor_scheduler_initial_delay_ms, @default_initial_ms)
          )

        %{state | timer: Process.send_after(self(), :tick, initial)}
      else
        state
      end

    {:ok, state}
  end

  @impl true
  def handle_info(:tick, %{enabled: false} = state), do: {:noreply, state}

  def handle_info(:tick, state) do
    state = state |> maybe_docket() |> maybe_functioning()
    {:noreply, %{state | timer: Process.send_after(self(), :tick, state.tick_ms)}}
  end

  @impl true
  def handle_call({:run_now, :docket_review}, _from, state) do
    {reply, state} = docket_review(state, :operator)
    {:reply, reply, state}
  end

  def handle_call({:run_now, :general_functioning}, _from, state) do
    {reply, state} = functioning_review(state, :operator)
    {:reply, reply, state}
  end

  def handle_call(:status, _from, state) do
    {:reply,
     Map.take(state, [
       :enabled,
       :last_docket,
       :last_functioning,
       :last_due,
       :docket_every,
       :functioning_every,
       :tick_ms
     ]), state}
  end

  defp maybe_docket(state) do
    {due?, state} = due(state, :docket_review, state.docket_every)

    if due? do
      {_reply, state} = docket_review(state, :schedule)
      state
    else
      state
    end
  end

  defp maybe_functioning(state) do
    {due?, state} = due(state, :general_functioning, state.functioning_every)

    if due? do
      {_reply, state} = functioning_review(state, :schedule)
      state
    else
      state
    end
  end

  defp due(state, _kind, every) when every <= 0, do: {true, state}

  defp due(state, kind, every) do
    answer = safe_due(state.due_fn, kind, every)
    seen = %{answer: describe(answer), read_at: DateTime.to_iso8601(DateTime.utc_now())}
    {match?({:due, _}, answer), %{state | last_due: Map.put(state.last_due, kind, seen)}}
  end

  defp describe({:due, nil}), do: "due: no audit of this kind on record"
  defp describe({:due, %DateTime{} = last}), do: "due: last opened #{DateTime.to_iso8601(last)}"

  defp describe({:not_due, %DateTime{} = last}),
    do: "not due: last opened #{DateTime.to_iso8601(last)}"

  defp describe({:unreadable, reason}),
    do: "store unreadable, nothing run: #{inspect(reason, limit: 5, printable_limit: 120)}"

  defp describe(other), do: inspect(other, limit: 5, printable_limit: 120)

  @spec store_due(:docket_review | :general_functioning, non_neg_integer(), keyword()) ::
          Crane.Governance.ReviewCadence.answer()
  def store_due(kind, every_ms, opts \\ []) do
    Crane.Governance.ReviewCadence.due(
      "auditor:public",
      "audit_opened",
      max(div(every_ms, 1_000), 1),
      Keyword.put(opts, :match, &marks?(kind, &1))
    )
  end

  @doc false
  def marks?(:general_functioning, payload),
    do: field(payload, :kind) == "general_functioning" and field(payload, :scope) == "global"

  def marks?(:docket_review, payload) do
    trigger =
      payload
      |> Map.get("trigger", Map.get(payload, :trigger))
      |> then(&if(is_map(&1), do: &1, else: %{}))

    field(payload, :kind) == "docket_review" and
      field(trigger, :source) in ["schedule", "operator"]
  end

  defp field(map, key) when is_map(map) do
    case Map.get(map, key, Map.get(map, to_string(key))) do
      nil -> nil
      v -> to_string(v)
    end
  end

  defp safe_due(fun, kind, every) do
    fun.(kind, every)
  rescue
    e ->
      Crane.FailSoft.record("scheduler.safe_due", e)
      {:unreadable, Exception.message(e)}
  catch
    :exit, reason ->
      Crane.FailSoft.record("scheduler.safe_due", {:exit, reason})
      {:unreadable, {:exit, reason}}
  end

  defp docket_review(state, source) do
    case safe(state.pending_fn) do
      [] ->
        {{:skip, :nothing_pending}, %{state | last_docket: now_iso()}}

      items ->
        reply =
          state.request_fn.(:global,
            kind: :docket_review,
            trigger: %{source: source, ref: "scheduler", by: "auditor:scheduler"},
            items: Enum.map(items, & &1.id)
          )

        {reply, %{state | last_docket: now_iso()}}
    end
  end

  defp functioning_review(state, source) do
    reply =
      state.request_fn.(:global,
        kind: :general_functioning,
        trigger: %{source: source, ref: "scheduler", by: "auditor:scheduler"}
      )

    {reply, %{state | last_functioning: now_iso()}}
  end

  defp safe(fun) do
    fun.()
  rescue
    e ->
      Crane.FailSoft.record("scheduler.safe", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("scheduler.safe", {:exit, reason})
      []
  end

  defp now_iso, do: DateTime.to_iso8601(DateTime.utc_now())
end
