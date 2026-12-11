# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Connectors.ErrorLog do
  @moduledoc """
  Keeps an index of connector error records, each with an id, connector name, kind, timestamp,
  raw payload, and metadata, and lets an operator attach a decision to a record. Records live
  in an ETS table capped per connector and are also appended to the event stream and to a
  per-connector NDJSON file. Raw payloads over the size limit keep their head and tail, with
  the omitted byte count recorded. Lookups by id fall back to rebuilding a record from the
  event stream. File writes run asynchronously in a GenServer.
  - record/4 stores an error and returns its id, or "cerr-unrecorded" if recording fails
  - decide/4 attaches acted, ignored, deleted, or filed, with the deciding party and an
    optional note
  - get/1, recent/2, undecided/1, and for_job/1 query stored records
  - reset/0 clears the index
  """

  use GenServer
  require Logger

  alias Crane.EventLog

  @table :crane_connector_errors
  @stream "connector:errors"
  @max_raw_bytes 256_000
  @head_bytes 200_000
  @tail_bytes 40_000
  @index_per_connector 500
  @decisions ~w(acted ignored deleted filed)

  @type record :: %{
          id: String.t(),
          connector: String.t(),
          kind: String.t(),
          at: String.t(),
          at_ms: integer(),
          seq: integer(),
          raw: String.t(),
          truncated_bytes: non_neg_integer(),
          meta: map(),
          decision:
            nil | %{decision: String.t(), by: String.t(), note: String.t() | nil, at: String.t()}
        }

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @spec decisions() :: [String.t()]
  def decisions, do: @decisions

  @spec record(String.t(), String.t() | atom(), term(), map()) :: String.t()
  def record(connector, kind, raw, meta \\ %{}) do
    ensure_table()
    now_ms = System.system_time(:millisecond)
    seq = System.unique_integer([:monotonic, :positive])
    id = "cerr-" <> (:crypto.strong_rand_bytes(6) |> Base.encode16(case: :lower))
    {text, truncated} = raw_text(raw)

    rec = %{
      id: id,
      connector: to_string(connector),
      kind: to_string(kind),
      at: DateTime.utc_now() |> DateTime.to_iso8601(),
      at_ms: now_ms,
      seq: seq,
      raw: text,
      truncated_bytes: truncated,
      meta: safe_meta(meta),
      decision: nil
    }

    :ets.insert(@table, {{rec.connector, now_ms, seq}, rec})
    trim(rec.connector)

    safe_append("connector_error", %{
      id: id,
      connector: rec.connector,
      kind: rec.kind,
      at: rec.at,
      raw: text,
      truncated_bytes: truncated,
      meta: rec.meta
    })

    GenServer.cast(__MODULE__, {:write, rec.connector, line(rec)})
    id
  rescue
    e ->
      Logger.warning("[connector_errors] record failed: #{Exception.message(e)}")
      "cerr-unrecorded"
  catch
    :exit, _ -> "cerr-unrecorded"
  end

  @spec decide(String.t(), String.t(), String.t(), String.t() | nil) :: :ok | {:error, term()}
  def decide(id, decision, by, note \\ nil)

  def decide(id, decision, by, note) when is_binary(id) and is_binary(by) do
    decision = to_string(decision)

    cond do
      decision not in @decisions ->
        {:error, :bad_decision}

      true ->
        case find(id) || rehydrate(id) do
          nil ->
            {:error, :unknown_id}

          {key, rec} ->
            d = %{
              decision: decision,
              by: by,
              note: note,
              at: DateTime.utc_now() |> DateTime.to_iso8601()
            }

            updated = %{rec | decision: d}
            :ets.insert(@table, {key, updated})

            safe_append("connector_error_decided", %{
              id: id,
              connector: rec.connector,
              kind: rec.kind,
              decision: decision,
              by: by,
              note: note
            })

            GenServer.cast(__MODULE__, {:write, rec.connector, line(%{id: id, decision: d})})
            :ok
        end
    end
  rescue
    _ -> {:error, :unavailable}
  catch
    :exit, _ -> {:error, :unavailable}
  end

  def decide(_, _, _, _), do: {:error, :bad_args}

  @spec get(String.t()) :: record() | nil
  def get(id) when is_binary(id) do
    case find(id) || rehydrate(id) do
      {_, rec} -> rec
      nil -> nil
    end
  end

  def get(_), do: nil

  @spec recent(String.t() | nil, pos_integer()) :: [record()]
  def recent(connector \\ nil, n \\ 20) do
    connector
    |> all()
    |> Enum.reject(&deleted?/1)
    |> Enum.take(n)
  end

  @spec undecided(String.t() | nil) :: [record()]
  def undecided(connector \\ nil) do
    connector
    |> all()
    |> Enum.filter(&is_nil(&1.decision))
  end

  @spec for_job(String.t()) :: [record()]
  def for_job(job_id) when is_binary(job_id) do
    nil
    |> all()
    |> Enum.filter(fn r -> Map.get(r.meta, "job_id") == job_id end)
    |> Enum.reverse()
  end

  def for_job(_), do: []

  @spec connectors() :: [String.t()]
  def connectors, do: nil |> all() |> Enum.map(& &1.connector) |> Enum.uniq() |> Enum.sort()

  @spec to_map(record()) :: map()
  def to_map(%{} = r) do
    %{
      "id" => r.id,
      "connector" => r.connector,
      "kind" => r.kind,
      "at" => r.at,
      "raw" => r.raw,
      "truncated_bytes" => r.truncated_bytes,
      "meta" => r.meta,
      "decision" => r.decision && Map.new(r.decision, fn {k, v} -> {to_string(k), v} end)
    }
  end

  @spec reset() :: :ok
  def reset do
    case :ets.whereis(@table) do
      :undefined -> :ok
      _ -> :ets.delete_all_objects(@table) && :ok
    end
  end

  @spec current_job() :: String.t() | nil
  def current_job, do: Process.get(:crane_connector_job_id)

  @doc false
  def put_current_job(job_id) when is_binary(job_id),
    do: Process.put(:crane_connector_job_id, job_id)

  def put_current_job(_), do: :ok

  @spec dir() :: String.t()
  def dir, do: Application.get_env(:crane, :connector_error_log_dir, "/data/connector-errors")

  @impl true
  def init(_opts) do
    ensure_table()
    {:ok, %{warned: MapSet.new()}}
  end

  @impl true
  def handle_cast({:write, connector, line}, state) do
    path = Path.join(dir(), safe_name(connector) <> ".ndjson")

    result =
      with :ok <- File.mkdir_p(dir()) do
        File.write(path, line <> "\n", [:append])
      end

    case result do
      :ok ->
        {:noreply, state}

      {:error, reason} ->
        if MapSet.member?(state.warned, connector) do
          {:noreply, state}
        else
          Logger.warning(
            "[connector_errors] cannot append #{path} (#{inspect(reason)}); the event stream still holds the record"
          )

          {:noreply, %{state | warned: MapSet.put(state.warned, connector)}}
        end
    end
  end

  def handle_cast(_, state), do: {:noreply, state}

  @doc false
  def ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [:named_table, :public, :ordered_set, read_concurrency: true])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  defp all(connector) do
    case :ets.whereis(@table) do
      :undefined ->
        []

      _ ->
        pattern = if is_binary(connector), do: {{connector, :_, :_}, :_}, else: {{:_, :_, :_}, :_}

        @table
        |> :ets.match_object(pattern)
        |> Enum.map(&elem(&1, 1))
        |> Enum.sort_by(&{-&1.at_ms, -&1.seq})
    end
  rescue
    e ->
      Crane.FailSoft.record("error_log.all", e)
      []
  end

  defp find(id) do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      _ ->
        @table
        |> :ets.match_object({{:_, :_, :_}, :_})
        |> Enum.find(fn {_key, rec} -> rec.id == id end)
    end
  rescue
    _ -> nil
  end

  @stream_scan 5_000

  defp rehydrate(id) do
    events = stream_fn().(@stream, @stream_scan)

    case Enum.find(events, fn e ->
           e.type == "connector_error" and field(e.payload, "id") == id
         end) do
      nil ->
        nil

      e ->
        decided =
          Enum.find(events, fn d ->
            d.type == "connector_error_decided" and field(d.payload, "id") == id
          end)

        at = field(e.payload, "at")
        at_ms = at_ms(at)
        seq = System.unique_integer([:monotonic, :positive])

        rec = %{
          id: id,
          connector: to_string(field(e.payload, "connector")),
          kind: to_string(field(e.payload, "kind")),
          at: at,
          at_ms: at_ms,
          seq: seq,
          raw: to_string(field(e.payload, "raw") || ""),
          truncated_bytes: field(e.payload, "truncated_bytes") || 0,
          meta: field(e.payload, "meta") || %{},
          decision:
            decided &&
              %{
                decision: field(decided.payload, "decision"),
                by: field(decided.payload, "by"),
                note: field(decided.payload, "note"),
                at: decided.at && to_string(decided.at)
              }
        }

        ensure_table()
        key = {rec.connector, at_ms, seq}
        :ets.insert(@table, {key, rec})
        {key, rec}
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp field(payload, key) when is_map(payload) do
    case Map.fetch(payload, key) do
      {:ok, v} -> v
      :error -> Map.get(payload, String.to_existing_atom(key))
    end
  rescue
    ArgumentError -> nil
  end

  defp field(_, _), do: nil

  defp at_ms(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> 0
    end
  end

  defp at_ms(_), do: 0

  defp stream_fn,
    do: Application.get_env(:crane, :connector_error_log_stream_fn, &EventLog.recent/2)

  defp deleted?(%{decision: %{decision: "deleted"}}), do: true
  defp deleted?(_), do: false

  defp trim(connector) do
    keys =
      @table
      |> :ets.match_object({{connector, :_, :_}, :_})
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    excess = length(keys) - @index_per_connector
    if excess > 0, do: keys |> Enum.take(excess) |> Enum.each(&:ets.delete(@table, &1))
    :ok
  rescue
    _ -> :ok
  end

  @doc false
  def raw_text(raw) do
    text =
      cond do
        is_binary(raw) ->
          raw

        true ->
          case Jason.encode(Crane.JsonSafe.sanitize(raw)) do
            {:ok, json} -> json
            _ -> inspect(raw, limit: :infinity, printable_limit: :infinity)
          end
      end

    size = byte_size(text)

    if size > @max_raw_bytes do
      head = binary_part(text, 0, @head_bytes)
      tail = binary_part(text, size - @tail_bytes, @tail_bytes)
      dropped = size - @head_bytes - @tail_bytes
      {head <> "\n…[#{dropped} bytes omitted by Crane.Connectors.ErrorLog]…\n" <> tail, dropped}
    else
      {text, 0}
    end
  rescue
    _ -> {inspect(raw, limit: :infinity, printable_limit: :infinity), 0}
  end

  defp safe_meta(meta) when is_map(meta) do
    meta
    |> Map.new(fn {k, v} -> {to_string(k), meta_value(v)} end)
  rescue
    e ->
      Crane.FailSoft.record("error_log.safe_meta", e)
      %{}
  end

  defp safe_meta(_), do: %{}

  defp meta_value(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp meta_value(v) when is_atom(v), do: Atom.to_string(v)
  defp meta_value(v), do: inspect(v, limit: 50, printable_limit: 500)

  defp line(map) do
    map
    |> Map.new(fn {k, v} ->
      {to_string(k),
       if(is_map(v) and not is_struct(v),
         do: Map.new(v, fn {k2, v2} -> {to_string(k2), v2} end),
         else: v
       )}
    end)
    |> Crane.JsonSafe.sanitize()
    |> Jason.encode!()
  rescue
    _ -> Jason.encode!(%{"id" => Map.get(map, :id), "encode_failed" => true})
  end

  defp safe_append(type, payload) do
    EventLog.append(@stream, type, payload)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_name(connector), do: connector |> String.replace(~r/[^a-zA-Z0-9_.-]/, "_")
end
