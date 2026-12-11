# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventStats do
  @moduledoc """
  Read-only aggregate queries over the eventstore tables. It runs count, count_distinct,
  group_by_type and group_by_day operations, filtered by stream, stream prefix, event type,
  and a created_at window, and returns shaped maps. Each query runs in a read-only transaction
  with a statement timeout, and grouped results are capped at a fixed maximum. It also
  summarizes recent tool_failed events for a given tool and failure class. Errors are returned
  as tagged tuples rather than raised.
  - run/2 executes one aggregate operation and adds stream facts when a stream filter is
    given.
  - build/2 returns the SQL and parameters for an operation without running it.
  - tool_failures/3 reports failure counts, distinct jobs and actors, the time range, and the
    newest failing jobs.
  - valid_field?/1 checks a field name against a safe identifier pattern.
  - operations/0 and max_groups/0 expose the allowed operations and the group cap.
  """

  alias Crane.Repo

  @operations ~w(count count_distinct group_by_type group_by_day)
  @statement_timeout_ms 5_000
  @max_groups 500
  @field_pattern ~r/\A[A-Za-z_][A-Za-z0-9_]{0,63}\z/

  @type op :: String.t()
  @type filters :: %{
          optional(:stream) => String.t(),
          optional(:stream_prefix) => String.t(),
          optional(:event_type) => String.t(),
          optional(:since) => DateTime.t(),
          optional(:until) => DateTime.t(),
          optional(:field) => String.t()
        }

  @spec operations() :: [String.t()]
  def operations, do: @operations

  @spec max_groups() :: pos_integer()
  def max_groups, do: @max_groups

  @spec valid_field?(term()) :: boolean()
  def valid_field?(field) when is_binary(field), do: Regex.match?(@field_pattern, field)
  def valid_field?(_), do: false

  @spec run(op(), filters()) :: {:ok, map()} | {:error, term()}
  def run(op, filters) when op in @operations do
    {sql, params} = build(op, filters)

    Repo.transaction(
      fn ->
        Repo.query!("SET TRANSACTION READ ONLY")
        Repo.query!("SET LOCAL statement_timeout = #{@statement_timeout_ms}")
        %{rows: rows} = Repo.query!(sql, params)
        result = shape(op, rows)

        case filters do
          %{stream: stream} -> Map.merge(result, stream_facts(stream))
          _ -> result
        end
      end,
      timeout: @statement_timeout_ms + 2_000
    )
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec tool_failures(String.t(), String.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def tool_failures(tool, class, limit \\ 6)
      when is_binary(tool) and is_binary(class) and is_integer(limit) and limit > 0 do
    where =
      " FROM eventstore.events e WHERE e.event_type = 'tool_failed' AND e.data->>'tool_name' = $1 AND e.data->>'failure_class' = $2"

    Repo.transaction(
      fn ->
        Repo.query!("SET TRANSACTION READ ONLY")
        Repo.query!("SET LOCAL statement_timeout = #{@statement_timeout_ms}")

        %{rows: [[n, jobs, actors, first, last]]} =
          Repo.query!(
            "SELECT count(*), count(DISTINCT e.data->>'job_id'), count(DISTINCT e.data->>'actor_id'), min(e.created_at), max(e.created_at)" <>
              where,
            [tool, class]
          )

        %{rows: rows} =
          Repo.query!(
            "SELECT e.data->>'job_id', min(e.data->>'actor_id'), max(e.created_at), count(*)" <>
              where <>
              " AND e.data ? 'job_id' GROUP BY 1 ORDER BY 3 DESC LIMIT $3",
            [tool, class, limit]
          )

        %{
          count: n,
          jobs: jobs,
          actors: actors,
          first_at: iso(first),
          last_at: iso(last),
          newest:
            Enum.map(rows, fn [j, a, at, k] -> %{job_id: j, actor_id: a, at: iso(at), rows: k} end)
        }
      end,
      timeout: @statement_timeout_ms + 2_000
    )
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec build(op(), filters()) :: {String.t(), list()}
  def build(op, filters) do
    {where, params} = where_clause(filters)

    case op do
      "count" ->
        {"SELECT count(*), min(e.created_at), max(e.created_at) FROM eventstore.events e" <>
           where, params}

      "count_distinct" ->
        n = length(params) + 1

        {"SELECT count(DISTINCT e.data->>($#{n}::text)), count(*), count(*) FILTER (WHERE e.data ? ($#{n}::text)), " <>
           "min(e.created_at), max(e.created_at) FROM eventstore.events e" <> where,
         params ++ [filters.field]}

      "group_by_type" ->
        {"SELECT e.event_type, count(*), count(*) OVER () FROM eventstore.events e" <>
           where <>
           " GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT #{@max_groups}", params}

      "group_by_day" ->
        {"SELECT to_char(date_trunc('day', e.created_at AT TIME ZONE 'UTC'), 'YYYY-MM-DD'), count(*), " <>
           "count(*) OVER () FROM eventstore.events e" <>
           where <> " GROUP BY 1 ORDER BY 1 LIMIT #{@max_groups}", params}
    end
  end

  defp where_clause(filters) do
    clauses =
      [
        stream:
          "EXISTS (SELECT 1 FROM eventstore.stream_events se JOIN eventstore.streams s " <>
            "ON s.stream_id = se.stream_id WHERE se.event_id = e.event_id AND s.stream_uuid = $?)",
        stream_prefix:
          "EXISTS (SELECT 1 FROM eventstore.stream_events se JOIN eventstore.streams s " <>
            "ON s.stream_id = se.stream_id WHERE se.event_id = e.event_id AND s.stream_uuid LIKE $? ESCAPE '\\')",
        event_type: "e.event_type = $?",
        since: "e.created_at >= $?",
        until: "e.created_at < $?"
      ]
      |> Enum.filter(fn {key, _} -> Map.has_key?(filters, key) end)

    {sqls, params} =
      clauses
      |> Enum.with_index(1)
      |> Enum.map(fn {{key, frag}, i} ->
        {String.replace(frag, "$?", "$#{i}"), param(key, Map.fetch!(filters, key))}
      end)
      |> Enum.unzip()

    case sqls do
      [] -> {"", []}
      _ -> {" WHERE " <> Enum.join(sqls, " AND "), params}
    end
  end

  defp param(:stream_prefix, prefix), do: String.replace(prefix, ~r/([\\%_])/, "\\\\\\1") <> "%"
  defp param(_key, value), do: value

  defp shape("count", [[n, first, last]]),
    do: %{count: n, first_at: iso(first), last_at: iso(last)}

  defp shape("count_distinct", [[distinct, matched, with_field, first, last]]) do
    %{
      count_distinct: distinct,
      matched_events: matched,
      events_with_field: with_field,
      first_at: iso(first),
      last_at: iso(last)
    }
  end

  defp shape(_group_op, rows) do
    %{
      groups: Enum.map(rows, fn [key, n, _total] -> [key, n] end),
      groups_total:
        case rows do
          [[_, _, total] | _] -> total
          [] -> 0
        end
    }
  end

  defp stream_facts(stream) do
    %{rows: [[found, last]]} =
      Repo.query!(
        "SELECT EXISTS (SELECT 1 FROM eventstore.streams WHERE stream_uuid = $1), " <>
          "(SELECT max(e.created_at) FROM eventstore.events e JOIN eventstore.stream_events se " <>
          "ON se.event_id = e.event_id JOIN eventstore.streams s ON s.stream_id = se.stream_id " <>
          "WHERE s.stream_uuid = $1)",
        [stream]
      )

    %{stream_found: found, stream_last_event_at: iso(last)}
  end

  defp iso(nil), do: nil
  defp iso(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso(%NaiveDateTime{} = dt), do: NaiveDateTime.to_iso8601(dt) <> "Z"
  defp iso(other), do: to_string(other)
end
