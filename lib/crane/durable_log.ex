# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DurableLog do
  @moduledoc """
  Writes and reads durable events in the event store, grouped by stream, correlation, and
  causation identifiers. append_durable/4 stores one event and replaces NUL characters in the
  payload and metadata with a visible marker, recording the count in metadata. Identifiers
  that are not UUIDs are mapped to UUIDs with a namespaced hash. Read functions return events
  in a flat map shape, and the cross-stream functions group correlated events into chains.
  Failures are returned as error tuples or logged, not raised.
  - append_durable/4: append one event to a stream
  - fetch/2 and recent/2: read the latest events from a stream
  - correlation_window/2: group recent correlated events into chains
  - chain/2: return the ordered events for one correlation id
  """

  require Logger
  @nul_mark "␀"
  @uuid_namespace <<0x8C, 0x3A, 0x51, 0xB2, 0x7E, 0x04, 0x4D, 0x19, 0x9A, 0xF3, 0x2C, 0x6E, 0xD8,
                    0x40, 0x5B, 0x77>>

  @spec append_durable(String.t(), String.t(), map(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def append_durable(stream, type, payload \\ %{}, opts \\ []) do
    event_id = Keyword.get(opts, :event_id) || Ecto.UUID.generate()
    causation_raw = Keyword.get(opts, :causation_id)
    correlation_raw = Keyword.get(opts, :correlation_id)

    {payload, nul_in_payload} = scrub_nul(payload)
    {metadata, nul_in_metadata} = scrub_nul(Keyword.get(opts, :metadata, %{}))
    nul_total = nul_in_payload + nul_in_metadata

    metadata =
      metadata
      |> maybe_put_raw("causation", causation_raw)
      |> maybe_put_raw("correlation", correlation_raw)
      |> maybe_mark_nul(nul_total)

    if nul_total > 0 do
      Logger.warning(
        "[durable_log] #{stream}/#{type}: replaced #{nul_total} NUL character(s) with " <>
          "#{@nul_mark} (U+2400) — jsonb cannot store \\u0000; metadata.nul_scrubbed records the count"
      )
    end

    event = %EventStore.EventData{
      event_id: event_id,
      event_type: type,
      data: payload,
      metadata: metadata,
      causation_id: id_to_uuid(causation_raw),
      correlation_id: id_to_uuid(correlation_raw)
    }

    case Crane.EventStore.append_to_stream(stream, :any_version, [event]) do
      :ok -> {:ok, event_id}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec id_to_uuid(String.t() | nil) :: String.t() | nil
  def id_to_uuid(nil), do: nil

  def id_to_uuid(id) when is_binary(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        uuid

      :error ->
        <<u0::48, _::4, u1::12, _::2, u2::62, _rest::binary>> =
          :crypto.hash(:sha, @uuid_namespace <> id)

        Ecto.UUID.load!(<<u0::48, 5::4, u1::12, 2::2, u2::62>>)
    end
  end

  defp maybe_put_raw(metadata, _key, nil), do: metadata
  defp maybe_put_raw(metadata, key, value), do: Map.put(metadata, key, value)

  defp maybe_mark_nul(metadata, 0), do: metadata
  defp maybe_mark_nul(metadata, n), do: Map.put(metadata, "nul_scrubbed", n)

  @spec scrub_nul(term()) :: {term(), non_neg_integer()}
  def scrub_nul(term) do
    do_scrub(term)
  rescue
    _ -> {term, 0}
  end

  defp do_scrub(bin) when is_binary(bin) do
    case :binary.matches(bin, <<0>>) do
      [] -> {bin, 0}
      hits -> {:binary.replace(bin, <<0>>, @nul_mark, [:global]), length(hits)}
    end
  end

  defp do_scrub(%_{} = struct), do: {struct, 0}

  defp do_scrub(map) when is_map(map) do
    Enum.reduce(map, {%{}, 0}, fn {key, value}, {acc, count} ->
      {clean_key, key_nuls} = do_scrub(key)
      {clean_value, value_nuls} = do_scrub(value)
      {Map.put(acc, clean_key, clean_value), count + key_nuls + value_nuls}
    end)
  end

  defp do_scrub(list) when is_list(list), do: scrub_list(list, [], 0)

  defp do_scrub(tuple) when is_tuple(tuple) do
    {items, count} = scrub_list(Tuple.to_list(tuple), [], 0)
    {List.to_tuple(items), count}
  end

  defp do_scrub(other), do: {other, 0}

  defp scrub_list([item | rest], acc, count) do
    {clean_item, item_nuls} = do_scrub(item)
    scrub_list(rest, [clean_item | acc], count + item_nuls)
  end

  defp scrub_list([], acc, count), do: {Enum.reverse(acc), count}

  defp scrub_list(improper_tail, acc, count) do
    {clean_tail, tail_nuls} = do_scrub(improper_tail)
    {:lists.reverse(acc, clean_tail), count + tail_nuls}
  end

  @spec fetch(String.t(), pos_integer()) ::
          {:ok, [map()], %{status: :stream_has_events | :empty_stream}} | {:error, term()}
  def fetch(stream, limit \\ 50) when is_binary(stream) and is_integer(limit) and limit > 0 do
    case Crane.EventStore.read_stream_backward(stream, -1, limit) do
      {:ok, events} ->
        mapped =
          Enum.map(events, fn e ->
            %{id: e.event_number, type: e.event_type, payload: e.data, at: e.created_at}
          end)

        {:ok, mapped, %{status: :stream_has_events}}

      {:error, :stream_not_found} ->
        {:ok, [], %{status: :empty_stream}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec recent(String.t(), pos_integer()) :: [map()]
  def recent(stream, limit \\ 50) when is_binary(stream) do
    case fetch(stream, limit) do
      {:ok, events, _meta} ->
        events

      {:error, reason} ->
        Logger.warning("[durable_log] read failed: #{inspect(reason)}")
        []
    end
  end

  @spec distinct_correlation_ids(DateTime.t(), pos_integer()) :: [String.t()]
  def distinct_correlation_ids(since, limit \\ 5000) do
    case Crane.EventStore.read_all_streams_backward(-1, limit) do
      {:ok, events} ->
        events
        |> Enum.filter(fn e ->
          e.correlation_id != nil and
            DateTime.compare(e.created_at, since) != :lt
        end)
        |> Enum.map(fn e ->
          metadata = e.metadata || %{}
          Map.get(metadata, "correlation") || e.correlation_id
        end)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      {:error, reason} ->
        Logger.warning("[durable_log] distinct_correlation_ids failed: #{inspect(reason)}")
        []
    end
  rescue
    e ->
      Logger.warning("[durable_log] distinct_correlation_ids crashed: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Logger.warning("[durable_log] distinct_correlation_ids exited: #{inspect(reason)}")
      []
  end

  @spec correlation_window(DateTime.t(), pos_integer()) ::
          {:ok,
           %{
             chains: %{String.t() => [map()]},
             read: non_neg_integer(),
             oldest_at: DateTime.t() | nil
           }}
          | {:error, term()}
  def correlation_window(since, limit \\ 5000) do
    case Crane.EventStore.read_all_streams_backward(-1, limit) do
      {:ok, events} ->
        correlated = Enum.filter(events, &(&1.correlation_id != nil))

        active =
          correlated
          |> Enum.filter(&(DateTime.compare(&1.created_at, since) != :lt))
          |> MapSet.new(& &1.correlation_id)

        chains =
          correlated
          |> Enum.filter(&MapSet.member?(active, &1.correlation_id))
          |> Enum.group_by(& &1.correlation_id)
          |> Map.new(fn {uuid, newest_first} ->
            chain = newest_first |> Enum.reverse() |> Enum.map(&chain_event/1)
            {Enum.find_value(chain, uuid, & &1.correlation_id), chain}
          end)

        oldest_at =
          case List.last(events) do
            nil -> nil
            e -> e.created_at
          end

        {:ok, %{chains: chains, read: length(events), oldest_at: oldest_at}}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp chain_event(e) do
    metadata = e.metadata || %{}

    %{
      id: e.event_number,
      stream: e.stream_uuid,
      type: e.event_type,
      payload: e.data,
      event_id: e.event_id,
      causation_id: Map.get(metadata, "causation"),
      correlation_id: Map.get(metadata, "correlation"),
      at: e.created_at
    }
  end

  @spec chain(String.t(), pos_integer()) :: [map()]
  def chain(correlation_id, limit \\ 5000) do
    target_uuid = id_to_uuid(correlation_id)

    case Crane.EventStore.read_all_streams_backward(-1, limit) do
      {:ok, events} ->
        events
        |> Enum.filter(&(&1.correlation_id == target_uuid))
        |> Enum.map(fn e ->
          metadata = e.metadata || %{}

          %{
            id: e.event_number,
            stream: e.stream_uuid,
            type: e.event_type,
            payload: e.data,
            event_id: e.event_id,
            causation_id: Map.get(metadata, "causation"),
            correlation_id: Map.get(metadata, "correlation"),
            at: e.created_at
          }
        end)
        |> Enum.reverse()

      {:error, reason} ->
        Logger.warning("[durable_log] chain read failed: #{inspect(reason)}")
        []
    end
  rescue
    e ->
      Logger.warning("[durable_log] chain read crashed: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Logger.warning("[durable_log] chain read exited: #{inspect(reason)}")
      []
  end
end
