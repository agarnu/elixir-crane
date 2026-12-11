# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventLog do
  @moduledoc """
  This module is the write and read entry point for event streams. append/4 hands each event
  to a background task that makes the payload JSON-encodable, resolves a correlation id, and
  writes it to the durable log. If the durable write fails, the failure is counted and the
  event is passed to a fallback buffer. Reads go directly to the durable log. The module also
  keeps the durable insert-failure counter in persistent terms.
  - append/4 records an event asynchronously and returns :ok immediately.
  - recent/2 and fetch/2 read events from a stream through the durable log.
  - durable_failure_count/0 returns the number of failed durable inserts.
  - durable_count_24h/0 returns the number of events created in the last 24 hours, or nil on
    error.
  - init_counter/0 initializes the failure counter.
  """

  alias Crane.Repo
  require Logger
  @counter_key {__MODULE__, :insert_failures}
  @durable_slot 1

  @spec init_counter() :: :ok
  def init_counter do
    :persistent_term.put(@counter_key, :counters.new(1, [:write_concurrency]))
    :ok
  end

  @spec durable_failure_count() :: non_neg_integer()
  def durable_failure_count do
    case :persistent_term.get(@counter_key, nil) do
      nil -> 0
      ref -> :counters.get(ref, @durable_slot)
    end
  end

  defp count_failure(slot) do
    case :persistent_term.get(@counter_key, nil) do
      nil -> :ok
      ref -> :counters.add(ref, slot, 1)
    end
  end

  @spec append(String.t(), String.t(), map(), keyword()) :: :ok
  def append(stream, type, payload \\ %{}, opts \\ []) do
    Crane.Orchestrator.WatchSeat.Tap.count(stream, type, payload)

    start_task(fn ->
      safe = Crane.JsonSafe.ensure_encodable(payload)
      durable_insert(stream, type, safe, opts)
    end)

    :ok
  end

  defp start_task(fun) do
    case Task.Supervisor.start_child(Crane.EventLog.TaskSupervisor, fun) do
      {:ok, _pid} ->
        :ok

      {:ok, _pid, _info} ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[event_log] TaskSupervisor start_child failed (#{inspect(reason)}), falling back to bare Task.start"
        )

        Task.start(fun)
        :ok
    end
  rescue
    _ ->
      Task.start(fun)
      :ok
  catch
    :exit, _ ->
      Task.start(fun)
      :ok
  end

  defp durable_insert(stream, type, payload, opts) do
    correlation_id = Keyword.get(opts, :correlation_id) || free_correlation(stream, payload)
    causation_id = Keyword.get(opts, :causation_id)
    event_id = Keyword.get(opts, :event_id)

    durable_opts =
      [correlation_id: correlation_id, causation_id: causation_id]
      |> maybe_put_event_id(event_id)

    case Crane.DurableLog.append_durable(stream, type, payload, durable_opts) do
      {:ok, _event_id} ->
        :ok

      {:error, e} ->
        count_failure(@durable_slot)
        Logger.warning("[event_log] durable append failed: #{inspect(e)}")
        Crane.EventLog.FallbackBuffer.buffer(stream, type, payload, durable_opts)
    end
  end

  defp maybe_put_event_id(opts, nil), do: opts
  defp maybe_put_event_id(opts, event_id), do: Keyword.put(opts, :event_id, event_id)

  defp free_correlation("job:" <> job_id = stream, _payload) do
    case registered_correlation(job_id) do
      nil -> stream
      correlation_id -> correlation_id
    end
  end

  defp free_correlation(_stream, %{job_id: id}) when is_binary(id), do: "job:" <> id
  defp free_correlation(_stream, %{"job_id" => id}) when is_binary(id), do: "job:" <> id
  defp free_correlation(_stream, _payload), do: nil

  defp registered_correlation(job_id) do
    Crane.ContextBuffer.get_job_meta(job_id)[:correlation_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec durable_count_24h() :: non_neg_integer() | nil
  def durable_count_24h do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM eventstore.events WHERE created_at > now() - interval '24 hours'"
      )

    count
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec recent(String.t(), pos_integer()) :: [map()]
  def recent(stream, limit \\ 50) when is_binary(stream) do
    Crane.DurableLog.recent(stream, limit)
  end

  @spec fetch(String.t(), pos_integer()) ::
          {:ok, [map()], %{status: :stream_has_events | :empty_stream}} | {:error, term()}
  def fetch(stream, limit \\ 50) when is_binary(stream) do
    Crane.DurableLog.fetch(stream, limit)
  end
end
