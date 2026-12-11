# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.EventStats do
  @moduledoc """
  Tool that answers counting questions over the event store: total events, distinct values of
  a data field, counts per event type, and counts per day. It runs fixed, parameterised
  aggregates through Crane.EventStats and reports counts, type names, and dates, never event
  content. Each result states its unit and echoes the filters applied, and it names any
  parameters it does not support instead of silently ignoring them. Zero results are reported
  as measured counts, and read failures are returned as errors rather than as zero.

  - count: events matching the optional stream, event_type, since and until filters
  - count_distinct: distinct values of the data key named by field
  - group_by_type: event counts per event_type
  - group_by_day: event counts per day
  - stream accepts an exact id or a prefix ending in *
  """
  @behaviour Crane.Tool

  alias Crane.EventStats

  @stream_hint "ids carry a random suffix (job-12-ab12cd and job-12-ef34ab are different streams); " <>
                 "end a prefix with * to match many (\"job:*\")"

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:job_record_read],
      note:
        "read-only: fixed parameterised aggregates over eventstore.events inside a READ ONLY " <>
          "transaction with a 5s statement_timeout; returns counts, type names and dates, never event content"
    )
  end

  @impl true
  def describe do
    %{
      name: "event_stats",
      capabilities: [
        "event-count",
        "aggregate-query",
        "count-distinct",
        "event-trend",
        "event-stats"
      ],
      description:
        "COUNT over the event store: events, distinct values of a data field, per event_type, per day. " <>
          "For how-many / since-when / trend questions; job_record reads ONE record.",
      params: [
        %{
          name: "operation",
          type: "string",
          required: true,
          description: "count|count_distinct|group_by_type|group_by_day",
          default: nil
        },
        %{
          name: "field",
          type: "string",
          required: false,
          description: "data key for count_distinct, e.g. actor",
          default: nil
        },
        %{
          name: "stream",
          type: "string",
          required: false,
          description: "stream id, or prefix ending in * (job:*)",
          default: nil
        },
        %{
          name: "event_type",
          type: "string",
          required: false,
          description: "e.g. tool_call",
          default: nil
        },
        %{
          name: "since",
          type: "string",
          required: false,
          description: "ISO date/time, from (>=)",
          default: nil
        },
        %{
          name: "until",
          type: "string",
          required: false,
          description: "ISO date/time, before (<)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    with {:ok, op} <- operation(params),
         {:ok, filters} <- filters(op, params) do
      case run_fn().(op, filters) do
        {:ok, result} ->
          {:ok, op |> render(filters, result) |> with_ignored(ignored_params(params))}

        {:error, reason} ->
          {:error, :execution,
           "the event store could not be read (#{reason |> inspect() |> String.slice(0, 200)}). This is NOT a " <>
             "count of 0: nothing is known either way until the read succeeds."}
      end
    end
  end

  @known_params ~w(operation field stream event_type since until)

  @doc false
  def ignored_params(params) when is_map(params) do
    params
    |> Map.keys()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 in @known_params or String.starts_with?(&1, "__")))
    |> Enum.sort()
  end

  defp with_ignored(out, []), do: out

  defp with_ignored(out, ignored) do
    out
    |> Map.put(:ignored, ignored)
    |> Map.update(
      :note,
      ignored_note(ignored),
      &(&1 <> " " <> ignored_note(ignored))
    )
  end

  defp ignored_note(ignored) do
    "NOT APPLIED: #{Enum.join(ignored, ", ")} — this tool has no such parameter(s), so the result " <>
      "above does not filter on them (supported: #{Enum.join(@known_params, ", ")}; `field` counts " <>
      "distinct values for count_distinct only and never filters). A count that was meant to be " <>
      "restricted by them is NOT that count: say so, do not report it as the restricted one."
  end

  defp operation(params) do
    case params |> get("operation") |> trimmed() do
      op when is_binary(op) ->
        if op in EventStats.operations(),
          do: {:ok, op},
          else:
            {:error, :schema,
             "operation must be one of #{Enum.join(EventStats.operations(), " | ")}, got #{inspect(op)}"}

      nil ->
        {:error, :schema, "operation is required: #{Enum.join(EventStats.operations(), " | ")}"}
    end
  end

  defp filters(op, params) do
    with {:ok, acc} <- stream_filter(%{}, params |> get("stream") |> trimmed()),
         {:ok, acc} <- put_string(acc, :event_type, params |> get("event_type") |> trimmed()),
         {:ok, acc} <- put_time(acc, :since, params |> get("since") |> trimmed()),
         {:ok, acc} <- put_time(acc, :until, params |> get("until") |> trimmed()),
         {:ok, acc} <- field(acc, op, params |> get("field") |> trimmed()) do
      case acc do
        %{since: s, until: u} when is_struct(s, DateTime) and is_struct(u, DateTime) ->
          if DateTime.compare(s, u) == :lt,
            do: {:ok, acc},
            else: {:error, :schema, "since must be before until"}

        _ ->
          {:ok, acc}
      end
    end
  end

  defp stream_filter(acc, nil), do: {:ok, acc}

  defp stream_filter(acc, stream) do
    cond do
      String.ends_with?(stream, "*") ->
        case String.trim_trailing(stream, "*") do
          "" -> {:error, :schema, "a bare * matches every stream; omit stream instead"}
          prefix -> {:ok, Map.put(acc, :stream_prefix, prefix)}
        end

      true ->
        {:ok, Map.put(acc, :stream, stream)}
    end
  end

  defp put_string(acc, _key, nil), do: {:ok, acc}
  defp put_string(acc, key, value), do: {:ok, Map.put(acc, key, value)}

  defp put_time(acc, _key, nil), do: {:ok, acc}

  defp put_time(acc, key, text) do
    case parse_time(text) do
      {:ok, dt} ->
        {:ok, Map.put(acc, key, dt)}

      :error ->
        {:error, :schema,
         "#{key} must be an ISO-8601 date or date-time (YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ), got #{inspect(text)}"}
    end
  end

  defp field(_acc, "count_distinct", nil),
    do:
      {:error, :schema,
       "count_distinct needs field: the data key whose distinct values to count, e.g. actor"}

  defp field(acc, "count_distinct", field) do
    if EventStats.valid_field?(field),
      do: {:ok, Map.put(acc, :field, field)},
      else:
        {:error, :schema,
         "field must be one top-level data key matching [A-Za-z_][A-Za-z0-9_]*, got #{inspect(field)}"}
  end

  defp field(acc, _op, _field), do: {:ok, acc}

  @doc false
  def parse_time(text) do
    case DateTime.from_iso8601(text) do
      {:ok, dt, _offset} ->
        {:ok, dt}

      _ ->
        case Date.from_iso8601(text) do
          {:ok, d} -> {:ok, DateTime.new!(d, ~T[00:00:00], "Etc/UTC")}
          _ -> naive(text)
        end
    end
  end

  defp naive(text) do
    case NaiveDateTime.from_iso8601(text) do
      {:ok, n} -> {:ok, DateTime.from_naive!(n, "Etc/UTC")}
      _ -> :error
    end
  end

  defp get(params, key), do: Map.get(params, key, Map.get(params, String.to_atom(key)))

  defp trimmed(nil), do: nil

  defp trimmed(v) when is_binary(v),
    do: v |> String.trim() |> then(&if(&1 == "", do: nil, else: &1))

  defp trimmed(v), do: v |> to_string() |> trimmed()

  defp render(op, filters, result) do
    base = %{operation: op, unit: unit(op, filters), filters: echo(filters)}

    case op do
      "count" ->
        base |> Map.merge(result) |> with_zero_note(result.count, filters)

      "count_distinct" ->
        base
        |> Map.merge(distinct_fields(result))
        |> with_zero_note(result.matched_events, filters)
        |> field_note()

      _ ->
        groups(base, result, filters)
    end
  end

  @spec unit(String.t(), map()) :: String.t()
  def unit("count", filters),
    do: "events" <> of_type(filters) <> " (one row of the event store each)"

  def unit("group_by_day", filters),
    do: "events" <> of_type(filters) <> " per day: each group is day=number of events"

  def unit("group_by_type", _filters),
    do: "events per event type: each group is event_type=number of events"

  def unit("count_distinct", filters),
    do: "distinct values of data key #{inspect(Map.get(filters, :field))}"

  def unit(_, _), do: "events"

  defp of_type(%{event_type: t}) when is_binary(t), do: " of type #{t}"
  defp of_type(_), do: ""

  defp echo(filters) do
    Map.new(filters, fn
      {k, %DateTime{} = dt} -> {k, DateTime.to_iso8601(dt)}
      {k, v} -> {k, v}
    end)
  end

  defp distinct_fields(%{matched_events: 0} = result), do: Map.delete(result, :events_with_field)
  defp distinct_fields(result), do: result

  defp with_zero_note(out, n, filters) when n == 0 do
    note =
      case out do
        %{stream_found: false} ->
          "no stream is named #{inspect(filters.stream)} — NOT a stream with no events; #{@stream_hint}"

        %{stream_last_event_at: last} when is_binary(last) and is_map_key(filters, :since) ->
          "0 in this window, measured. The stream exists and its last event of any type is #{last}; " <>
            "if that is before since, the stream went quiet — call again WITHOUT since to count its whole history"

        %{stream_last_event_at: last} when is_binary(last) ->
          "0 is a measured count: the stream exists; its last event of any type is #{last}"

        _ when is_map_key(filters, :since) or is_map_key(filters, :until) ->
          "0 in this window, measured, not a failure; widen or drop since/until to look further back"

        _ ->
          "0 is a measured count, not a failure"
      end

    Map.put(out, :note, note)
  end

  defp with_zero_note(out, _n, _filters), do: out

  defp field_note(%{matched_events: m, events_with_field: 0} = out) when m > 0 do
    Map.put(
      out,
      :note,
      "#{m} events matched but none has data key #{inspect(out.filters.field)}; the key name is wrong for these events"
    )
  end

  defp field_note(out), do: out

  defp groups(base, %{groups: rows, groups_total: total} = result, filters) do
    extra = Map.drop(result, [:groups, :groups_total])
    base = base |> Map.merge(extra) |> Map.put(:groups_total, total)

    shown =
      Enum.reduce_while(rows, [], fn [key, n], acc ->
        next = acc ++ ["#{key}=#{n}"]

        candidate =
          Map.merge(base, %{groups: Enum.join(next, ", "), groups_shown: length(next)})
          |> Map.merge(%{truncated: true, note: more_note(total - length(next), filters)})

        if fits_window?(candidate), do: {:cont, next}, else: {:halt, acc}
      end)

    out = Map.merge(base, %{groups: Enum.join(shown, ", "), groups_shown: length(shown)})

    cond do
      length(shown) < total ->
        Map.merge(out, %{truncated: true, note: more_note(total - length(shown), filters)})

      total == 0 ->
        with_zero_note(out, 0, filters)

      true ->
        out
    end
  end

  defp more_note(left_out, filters),
    do: "#{left_out} more groups not shown (smallest counts); narrow with " <> narrowers(filters)

  defp narrowers(filters) do
    ~w(stream event_type since until)a
    |> Enum.reject(
      &(Map.has_key?(filters, &1) or (&1 == :stream and Map.has_key?(filters, :stream_prefix)))
    )
    |> Enum.map_join(", ", &Atom.to_string/1)
    |> case do
      "" -> "a tighter since/until"
      s -> s
    end
  end

  def fits_window?(result) do
    case Jason.encode(result) do
      {:ok, json} -> byte_size(json) <= Crane.LlmPrompt.observation_clip() - 150
      _ -> false
    end
  end

  defp run_fn, do: Application.get_env(:crane, :event_stats_run_fn, &EventStats.run/2)
end
