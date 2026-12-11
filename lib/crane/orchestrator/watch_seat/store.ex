# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat.Store do
  @moduledoc """
  Read-only query access to the event store for the watch seat. Each query runs in a read-only
  transaction with a statement timeout, and failures are returned as error tuples rather than
  raised. The module reports event counts per type and time window, job summaries grouped by
  channel and answering context, sampled raw event rows, and lookups for a single job. Events
  whose type starts with watch_ are excluded from the aggregate queries.
  - baselines/2: busiest and median counts per 15-minute bucket for each event type
  - window_counts/2: event counts by type within a time range
  - jobs/2: job_asked counts by channel and answering context, with sub-job counts
  - samples/3: recent event rows for the given types, with data truncated to sample_chars/0
  - job/1: channel, actor, answering context, parent and goal for one job stream
  """

  alias Crane.Repo

  @timeout_ms 20_000
  @samples_per_type 3
  @sample_chars 300

  def sample_chars, do: @sample_chars

  @spec baselines(DateTime.t(), DateTime.t()) :: {:ok, map()} | {:error, term()}
  def baselines(from, to) do
    sql = """
    WITH b AS (
      SELECT event_type, date_bin('15 minutes', created_at, TIMESTAMPTZ '2000-01-01') AS bucket, count(*) AS n
      FROM eventstore.events
      WHERE created_at >= $1 AND created_at < $2 AND event_type NOT LIKE 'watch\\_%'
      GROUP BY 1, 2)
    SELECT event_type, max(n), (percentile_cont(0.5) WITHIN GROUP (ORDER BY n))::int, count(*)
    FROM b GROUP BY 1
    """

    read(sql, [from, to], fn rows ->
      Map.new(rows, fn [t, mx, med, k] -> {t, %{busiest: mx, typical: med, windows: k}} end)
    end)
  end

  @spec window_counts(DateTime.t(), DateTime.t()) ::
          {:ok, [{String.t(), pos_integer()}]} | {:error, term()}
  def window_counts(from, to) do
    sql = """
    SELECT event_type, count(*) FROM eventstore.events
    WHERE created_at >= $1 AND created_at < $2 AND event_type NOT LIKE 'watch\\_%'
    GROUP BY 1 ORDER BY 2 DESC, 1
    """

    read(sql, [from, to], fn rows -> Enum.map(rows, fn [t, n] -> {t, n} end) end)
  end

  @spec jobs(DateTime.t(), DateTime.t()) :: {:ok, [map()]} | {:error, term()}
  def jobs(from, to) do
    sql = """
    SELECT coalesce(data->>'channel','?'),
           CASE WHEN data->>'conversation_id' LIKE ANY($3::text[]) THEN 'outside_session'
                WHEN data->>'conversation_id' IS NULL THEN 'own_loop'
                ELSE 'conversation' END,
           count(*), count(*) FILTER (WHERE data->>'parent_job' IS NOT NULL)
    FROM eventstore.events
    WHERE event_type = 'job_asked' AND created_at >= $1 AND created_at < $2
    GROUP BY 1, 2 ORDER BY 3 DESC LIMIT 12
    """

    read(sql, [from, to, outside_session_patterns()], fn rows ->
      Enum.map(rows, fn [ch, who, n, sub] ->
        %{channel: ch, answering: who, jobs: n, sub_jobs: sub}
      end)
    end)
  end

  @spec samples([String.t()], DateTime.t(), DateTime.t()) :: {:ok, [map()]} | {:error, term()}
  def samples([], _from, _to), do: {:ok, []}

  def samples(types, from, to) do
    sql = """
    SELECT event_type, stream_id, to_char(created_at AT TIME ZONE 'UTC','HH24:MI:SS'), left(data::text, $4), length(data::text)
    FROM (SELECT e.*, s.stream_id,
                 row_number() OVER (PARTITION BY e.event_type ORDER BY e.created_at DESC) AS rn
          FROM eventstore.events e
          LEFT JOIN LATERAL (SELECT st.stream_uuid AS stream_id FROM eventstore.stream_events se
                             JOIN eventstore.streams st ON st.stream_id = se.stream_id
                             WHERE se.event_id = e.event_id AND st.stream_uuid <> '$all' LIMIT 1) s ON true
          WHERE e.event_type = ANY($3) AND e.created_at >= $1 AND e.created_at < $2) x
    WHERE rn <= #{@samples_per_type}
    ORDER BY event_type, created_at DESC
    """

    read(sql, [from, to, types, @sample_chars], fn rows ->
      Enum.map(rows, fn [t, stream, at, data, len] ->
        %{
          type: t,
          stream: stream,
          at: at,
          data: data,
          full_chars: len,
          clipped: len > @sample_chars
        }
      end)
    end)
  end

  @spec job(String.t()) :: {:ok, map()} | {:error, term()}
  def job(job_id) when is_binary(job_id) do
    sql = """
    SELECT e.data->>'channel', e.data->>'actor_id',
           CASE WHEN e.data->>'conversation_id' LIKE ANY($2::text[]) THEN 'outside_session'
                WHEN e.data->>'conversation_id' IS NULL THEN 'own_loop'
                ELSE 'conversation' END,
           e.data->>'parent_job', e.data->>'goal'
    FROM eventstore.streams st
    JOIN eventstore.stream_events se ON se.stream_id = st.stream_id
    JOIN eventstore.events e ON e.event_id = se.event_id
    WHERE st.stream_uuid = $1 AND e.event_type = 'job_asked'
    ORDER BY e.created_at LIMIT 1
    """

    read(sql, ["job:" <> job_id, outside_session_patterns()], fn
      [[channel, actor, answering, parent, goal] | _] ->
        %{
          job: job_id,
          channel: channel,
          actor: actor,
          answering: answering,
          parent: parent,
          goal: goal
        }

      _ ->
        %{job: job_id, unknown: true}
    end)
  end

  def job(_), do: {:ok, %{job: "?", unknown: true}}

  defp outside_session_patterns do
    :crane
    |> Application.get_env(:watch_seat_outside_session_prefixes, [])
    |> Enum.map(&(String.replace(&1, ~r/[\\%_]/, "\\\\\\0") <> "%"))
  end

  defp read(sql, params, shape) do
    Repo.transaction(
      fn ->
        Repo.query!("SET TRANSACTION READ ONLY")
        Repo.query!("SET LOCAL statement_timeout = #{@timeout_ms}")
        %{rows: rows} = Repo.query!(sql, params)
        shape.(rows)
      end,
      timeout: @timeout_ms + 5_000
    )
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end
end
