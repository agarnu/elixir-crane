# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventLog.FallbackBuffer do
  @moduledoc """
  Holds event-log appends that could not be written to the durable store so they can be
  replayed later. Entries live in an in-memory queue mirrored to a newline-delimited file,
  which is reloaded at startup. A timer retries the oldest entry with exponential backoff
  after failures, and drops the oldest entry when the buffer is full. Errors classified as
  permanent are retried a limited number of times, then quarantined to a separate file with a
  marker event so the rest of the queue can drain.
  - buffer/4 queues an event for later replay
  - retry_now/0 triggers an immediate drain
  - health/0 reports counts, failure streak and last error
  - permanent?/1 classifies an error as non-retryable
  """

  use GenServer

  use Crane.Introspectable,
    name: "event_log_fallback",
    summary:
      "durable-append fallback buffer: pending, dropped, quarantined, the head's failure streak and last error",
    via: :health

  require Logger

  @max_buffered 1000
  @retry_interval_ms 5_000
  @max_backoff_ms 60_000
  @permanent_attempt_limit 3
  @escalate_after 45

  defstruct queue: :queue.new(),
            size: 0,
            dropped: 0,
            quarantined: 0,
            head_failures: 0,
            permanent_streak: 0,
            last_error: nil,
            last_quarantined: nil,
            escalated: false,
            timer: nil

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec buffer(String.t(), String.t(), map(), keyword()) :: :ok
  def buffer(stream, type, payload, durable_opts) do
    entry = %{
      stream: stream,
      type: type,
      payload: payload,
      durable_opts: durable_opts,
      buffered_at: DateTime.utc_now()
    }

    GenServer.cast(__MODULE__, {:buffer, entry})
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec pending_count() :: non_neg_integer()
  def pending_count do
    GenServer.call(__MODULE__, :pending_count)
  catch
    :exit, reason ->
      Crane.FailSoft.record("fallback_buffer.pending_count", {:exit, reason})
      0
  end

  @spec dropped_count() :: non_neg_integer()
  def dropped_count do
    GenServer.call(__MODULE__, :dropped_count)
  catch
    :exit, reason ->
      Crane.FailSoft.record("fallback_buffer.dropped_count", {:exit, reason})
      0
  end

  @spec quarantined_count() :: non_neg_integer()
  def quarantined_count do
    GenServer.call(__MODULE__, :quarantined_count)
  catch
    :exit, reason ->
      Crane.FailSoft.record("fallback_buffer.quarantined_count", {:exit, reason})
      0
  end

  @spec health() :: map()
  def health do
    GenServer.call(__MODULE__, :health)
  catch
    :exit, reason ->
      Crane.FailSoft.record("fallback_buffer.health", {:exit, reason})

      %{
        pending: 0,
        dropped: 0,
        quarantined: 0,
        head_failures: 0,
        last_error: "unavailable",
        last_quarantined: nil
      }
  end

  @spec permanent?(term()) :: boolean()
  def permanent?(%Postgrex.Error{postgres: %{code: code}}) when is_atom(code),
    do: permanent_code?(code)

  def permanent?(%Postgrex.Error{postgres: %{pg_code: pg}}) when is_binary(pg),
    do: permanent_class?(pg)

  def permanent?(%Postgrex.Error{}), do: false
  def permanent?(%DBConnection.ConnectionError{}), do: false
  def permanent?(%{__exception__: true}), do: true
  def permanent?(code) when is_atom(code), do: permanent_code?(code)
  def permanent?(_), do: false

  defp permanent_code?(name) do
    case Postgrex.ErrorCode.name_to_code(name) do
      code when is_binary(code) -> permanent_class?(code)
      _ -> false
    end
  rescue
    _ -> false
  end

  defp permanent_class?("22" <> _), do: true
  defp permanent_class?("23" <> _), do: true
  defp permanent_class?(_), do: false

  @doc false
  @spec retry_now() :: :ok
  def retry_now do
    send(__MODULE__, :retry)
    :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  def init(_opts) do
    {:ok, schedule(load_from_disk(), @retry_interval_ms)}
  end

  @impl true
  def handle_cast({:buffer, entry}, state) do
    {:noreply, enqueue(state, entry)}
  end

  @impl true
  def handle_call(:pending_count, _from, state), do: {:reply, state.size, state}
  def handle_call(:dropped_count, _from, state), do: {:reply, state.dropped, state}
  def handle_call(:quarantined_count, _from, state), do: {:reply, state.quarantined, state}

  def handle_call(:health, _from, state) do
    {:reply,
     %{
       pending: state.size,
       dropped: state.dropped,
       quarantined: state.quarantined,
       head_failures: state.head_failures,
       last_error: state.last_error,
       last_quarantined: state.last_quarantined
     }, state}
  end

  @impl true
  def handle_info(:retry, state) do
    {new_state, removed} = drain(%{state | timer: nil}, 0)
    if removed > 0, do: rewrite_disk(new_state)
    {:noreply, schedule(new_state, next_delay(new_state))}
  end

  defp schedule(state, delay) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: Process.send_after(self(), :retry, delay)}
  end

  defp next_delay(%{head_failures: 0}), do: @retry_interval_ms

  defp next_delay(%{head_failures: n}) do
    min(@retry_interval_ms * Integer.pow(2, min(n - 1, 10)), @max_backoff_ms)
  end

  defp enqueue(state, entry) do
    if state.size >= max_buffered() do
      Logger.warning(
        "[event_log_fallback] buffer full (#{max_buffered()}), dropping oldest buffered event"
      )

      new_state =
        case :queue.out(state.queue) do
          {{:value, _dropped}, trimmed} ->
            %{state | queue: :queue.in(entry, trimmed), dropped: state.dropped + 1}

          {:empty, _} ->
            %{state | dropped: state.dropped + 1}
        end

      rewrite_disk(new_state)
      new_state
    else
      append_to_disk(entry)
      %{state | queue: :queue.in(entry, state.queue), size: state.size + 1}
    end
  end

  defp drain(state, removed) do
    case :queue.out(state.queue) do
      {{:value, entry}, rest} ->
        case try_replay(entry) do
          :ok ->
            state = %{
              state
              | queue: rest,
                size: state.size - 1,
                head_failures: 0,
                permanent_streak: 0,
                escalated: false
            }

            drain(state, removed + 1)

          {:error, reason} ->
            permanent = permanent?(reason)
            streak = if permanent, do: state.permanent_streak + 1, else: 0

            state = %{
              state
              | head_failures: state.head_failures + 1,
                permanent_streak: streak,
                last_error: inspect(reason, limit: 20)
            }

            cond do
              permanent and streak >= permanent_attempt_limit() ->
                state = quarantine(entry, reason, streak, state)

                state = %{
                  state
                  | queue: rest,
                    size: state.size - 1,
                    head_failures: 0,
                    permanent_streak: 0,
                    escalated: false
                }

                drain(state, removed + 1)

              permanent ->
                {state, removed}

              true ->
                {maybe_escalate(state, entry, reason), removed}
            end
        end

      {:empty, _} ->
        {%{state | head_failures: 0, permanent_streak: 0, escalated: false}, removed}
    end
  end

  defp try_replay(entry) do
    case append_fn().(entry.stream, entry.type, entry.payload, entry.durable_opts) do
      {:ok, _event_id} ->
        :ok

      {:error, reason} ->
        Logger.debug("[event_log_fallback] replay still failing: #{inspect(reason, limit: 20)}")
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp maybe_escalate(%{escalated: false, head_failures: n} = state, entry, reason)
       when n >= @escalate_after do
    Logger.error(
      "[event_log_fallback] durable store unreachable: the oldest buffered event " <>
        "(#{entry.stream}/#{entry.type}) has failed #{n} consecutive replays, last: " <>
        "#{inspect(reason, limit: 20)}; #{state.size} event(s) waiting. Still retrying " <>
        "(transient), every #{div(@max_backoff_ms, 1000)}s."
    )

    %{state | escalated: true}
  end

  defp maybe_escalate(state, _entry, _reason), do: state

  defp quarantine(entry, reason, attempts, state) do
    now = DateTime.utc_now()
    file = quarantine_path()

    record = %{
      stream: entry.stream,
      type: entry.type,
      reason: inspect(reason, limit: 50),
      attempts: attempts,
      buffered_at: iso8601(entry.buffered_at),
      quarantined_at: DateTime.to_iso8601(now),
      durable_opts: Map.new(entry.durable_opts),
      payload: Crane.JsonSafe.sanitize(entry.payload)
    }

    line = Crane.JsonSafe.encode!(record)

    file_result =
      case File.write(file, line <> "\n", [:append]) do
        :ok -> :ok
        {:error, why} -> {:error, why}
      end

    marker = %{
      original_type: entry.type,
      reason: inspect(reason, limit: 20),
      attempts: attempts,
      buffered_at: iso8601(entry.buffered_at),
      payload_bytes: byte_size(line),
      quarantine_file: file,
      quarantine_file_written: file_result == :ok,
      note:
        "This #{entry.type} event was rejected by the store as unwritable (a deterministic " <>
          "rejection, not an outage) and is quarantined instead of retried. " <>
          "Its full payload is in quarantine_file."
    }

    marker_opts = Keyword.delete(entry.durable_opts, :event_id)

    marker_result =
      try do
        append_fn().(entry.stream, "event_log_quarantined", marker, marker_opts)
      rescue
        e -> {:error, e}
      catch
        :exit, why -> {:error, {:exit, why}}
      end

    Logger.error(
      "[event_log_fallback] QUARANTINED #{entry.stream}/#{entry.type} after #{attempts} " <>
        "permanent failures (#{inspect(reason, limit: 20)}): payload kept in #{file} " <>
        "(#{inspect(file_result)}), marker event #{inspect(marker_result, limit: 5)}. " <>
        "The rest of the buffer drains past it."
    )

    %{
      state
      | quarantined: state.quarantined + 1,
        last_quarantined: %{
          stream: entry.stream,
          type: entry.type,
          reason: inspect(reason, limit: 20),
          at: DateTime.to_iso8601(now),
          file: file
        }
    }
  end

  defp append_to_disk(entry) do
    case {encode_entry_safe(entry), File.open(fallback_path(), [:append, :utf8])} do
      {nil, {:ok, fd}} ->
        File.close(fd)

      {nil, _} ->
        :ok

      {line, {:ok, fd}} ->
        IO.write(fd, line <> "\n")
        File.close(fd)

      {_line, {:error, reason}} ->
        Logger.debug(
          "[event_log_fallback] path unavailable (#{inspect(reason)}), buffering in-memory only"
        )
    end
  end

  defp rewrite_disk(state) do
    contents =
      state.queue
      |> :queue.to_list()
      |> Enum.flat_map(fn entry ->
        case encode_entry_safe(entry) do
          nil -> []
          line -> [line <> "\n"]
        end
      end)
      |> Enum.join()

    case File.write(fallback_path(), contents) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning("[event_log_fallback] disk rewrite failed: #{inspect(reason)}")
    end
  end

  defp load_from_disk do
    case File.read(fallback_path()) do
      {:ok, content} ->
        entries =
          content
          |> String.split("\n", trim: true)
          |> Enum.flat_map(&decode_line/1)

        %__MODULE__{queue: :queue.from_list(entries), size: length(entries)}

      {:error, _reason} ->
        %__MODULE__{}
    end
  end

  defp encode_entry(entry) do
    Jason.encode!(%{
      stream: entry.stream,
      type: entry.type,
      payload: Crane.JsonSafe.sanitize(entry.payload),
      durable_opts: Map.new(entry.durable_opts),
      buffered_at: iso8601(entry.buffered_at)
    })
  end

  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso8601(ts) when is_binary(ts), do: ts
  defp iso8601(other), do: inspect(other)

  defp encode_entry_safe(entry) do
    encode_entry(entry)
  rescue
    e ->
      Logger.warning(
        "[event_log_fallback] dropping one unencodable entry " <>
          "(#{inspect(Map.get(entry, :stream))}/#{inspect(Map.get(entry, :type))}): #{Exception.message(e)}"
      )

      nil
  end

  defp decode_line(line) do
    case Jason.decode(line) do
      {:ok,
       %{
         "stream" => stream,
         "type" => type,
         "payload" => payload,
         "durable_opts" => opts
       } = decoded} ->
        [
          %{
            stream: stream,
            type: type,
            payload: payload,
            durable_opts: decode_opts(opts),
            buffered_at: Map.get(decoded, "buffered_at")
          }
        ]

      _ ->
        Logger.warning("[event_log_fallback] skipping corrupt/unrecognized buffer line on load")
        []
    end
  rescue
    _ ->
      Logger.warning("[event_log_fallback] skipping corrupt buffer line on load")
      []
  end

  defp decode_opts(opts) do
    Enum.map(opts, fn {k, v} -> {String.to_existing_atom(k), v} end)
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("fallback_buffer.decode_opts", e)
      []
  end

  defp fallback_path,
    do: Application.get_env(:crane, :eventlog_fallback_path, "/data/eventlog_fallback.ndjson")

  defp max_buffered, do: Application.get_env(:crane, :eventlog_fallback_max, @max_buffered)

  defp quarantine_path do
    Application.get_env(:crane, :eventlog_quarantine_path) ||
      Path.join(Path.dirname(fallback_path()), "eventlog_quarantine.ndjson")
  end

  defp permanent_attempt_limit,
    do:
      Application.get_env(:crane, :eventlog_fallback_permanent_attempts, @permanent_attempt_limit)

  defp append_fn,
    do:
      Application.get_env(
        :crane,
        :eventlog_fallback_append_fn,
        &Crane.DurableLog.append_durable/4
      )
end
