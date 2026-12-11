# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Rescue.Store do
  @moduledoc """
  Read-only diagnostic collector for the event store behind job streams. It resolves
  connection settings from application config or a URL environment variable, checks the schema
  name, and probes the TCP port before opening a single session set to read-only with a
  statement timeout. It returns one map with sections for database facts, recent events, event
  counts over a window, error-like event samples, and job streams opened but not closed. Each
  section runs separately, so a failed query is reported in its own section without stopping
  the rest.
  - collect/2 returns the report map; conn_opts/1 and from_url/1 build connection options.
  - bounds/0 reports the fixed scan and sample limits.
  - Profile keys: error_event_pattern, error_event_exclude, job_stream_prefix,
    job_open_events, job_terminal_events.
  - Options: events, window, payloads.
  """

  @query_timeout 8_000
  @job_scan 5_000
  @open_jobs_shown 40
  @error_samples 8

  def bounds,
    do: %{
      job_streams_scanned: @job_scan,
      open_jobs_shown: @open_jobs_shown,
      error_samples: @error_samples
    }

  @spec conn_opts(map()) :: {:ok, keyword()} | {:error, term()}
  def conn_opts(profile) do
    app = String.to_atom(Map.get(profile, "app", "crane"))
    repo = Module.concat([Map.get(profile, "store_repo", "Crane.Repo")])
    cfg = Application.get_env(app, repo, [])
    url = cfg[:url] || System.get_env(Map.get(profile, "store_url_env", "DATABASE_URL"))

    cond do
      is_binary(url) and url != "" ->
        from_url(url)

      is_binary(cfg[:hostname]) and is_binary(cfg[:database]) ->
        {:ok, Keyword.take(cfg, [:hostname, :port, :username, :password, :database])}

      true ->
        {:error, :not_configured}
    end
  end

  @doc false
  def from_url(url) do
    uri = URI.parse(url)
    {user, pass} = userinfo(uri.userinfo)
    db = (uri.path || "") |> String.trim_leading("/")

    if is_binary(uri.host) and uri.host != "" and db != "" do
      {:ok,
       [hostname: uri.host, port: uri.port || 5432, database: db] ++
         if(user, do: [username: user], else: []) ++ if(pass, do: [password: pass], else: [])}
    else
      {:error, :unparseable_store_url}
    end
  end

  defp userinfo(nil), do: {nil, nil}

  defp userinfo(info) do
    case String.split(info, ":", parts: 2) do
      [u, p] -> {URI.decode(u), URI.decode(p)}
      [u] -> {URI.decode(u), nil}
    end
  end

  def schema(profile) do
    app = String.to_atom(Map.get(profile, "app", "crane"))
    mod = Module.concat([Map.get(profile, "store_schema_from", "Crane.EventStore")])

    schema =
      Application.get_env(app, mod, [])[:schema] || Map.get(profile, "store_schema") || "public"

    if Regex.match?(~r/^[a-z_][a-z0-9_]*$/, schema),
      do: {:ok, schema},
      else: {:error, {:bad_schema_name, schema}}
  end

  @spec collect(map(), map()) :: map()
  def collect(profile, opts) do
    with {:ok, conn} <- conn_opts(profile),
         {:ok, schema} <- schema(profile) do
      tcp = tcp_probe(conn[:hostname], conn[:port] || 5432)

      case tcp do
        :ok ->
          query_all(conn, schema, profile, opts) |> Map.put(:tcp, "ok")

        {:error, reason} ->
          %{
            reachable: false,
            tcp: inspect(reason),
            host: conn[:hostname],
            port: conn[:port] || 5432
          }
      end
    else
      {:error, reason} ->
        %{reachable: false, configured: reason != :not_configured, error: inspect(reason)}
    end
  end

  defp tcp_probe(host, port) do
    case :gen_tcp.connect(String.to_charlist(host), port, [:binary, active: false], 3_000) do
      {:ok, sock} ->
        :gen_tcp.close(sock)
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp query_all(conn, schema, profile, opts) do
    {:ok, _} = Application.ensure_all_started(:postgrex)

    conn =
      conn ++
        [
          pool_size: 1,
          backoff_type: :stop,
          max_restarts: 0,
          show_sensitive_data_on_connection_error: false,
          parameters: [
            application_name: "crane_rescue",
            default_transaction_read_only: "on",
            statement_timeout: Integer.to_string(@query_timeout)
          ]
        ]

    {:ok, pid} = Postgrex.start_link(conn)

    try do
      case q(pid, "SELECT stream_version FROM #{schema}.streams WHERE stream_id = 0", []) do
        {:ok, [[head]]} when is_integer(head) ->
          base = %{reachable: true, schema: schema, events_total: head, host: conn[:hostname]}

          base
          |> Map.put(:database, part(fn -> database(pid) end))
          |> Map.put(:tail, part(fn -> tail(pid, schema, head, opts) end))
          |> Map.put(:window, part(fn -> window(pid, schema, head, opts) end))
          |> Map.put(:errors, part(fn -> errors(pid, schema, head, profile, opts) end))
          |> Map.put(:open_jobs, part(fn -> open_jobs(pid, schema, profile) end))

        {:ok, _other} ->
          %{
            reachable: true,
            schema: schema,
            error: "unexpected_schema: no all-events stream in #{schema}.streams"
          }

        {:error, reason} ->
          %{reachable: true, schema: schema, error: reason}
      end
    after
      if Process.alive?(pid), do: GenServer.stop(pid, :normal, 2_000)
    end
  end

  defp part(fun) do
    fun.()
  rescue
    e -> %{error: Exception.message(e)}
  catch
    kind, reason -> %{error: "#{kind}: #{inspect(reason)}"}
  end

  defp q(pid, sql, params) do
    case Postgrex.query(pid, sql, params, timeout: @query_timeout + 2_000) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, %{postgres: %{message: msg}}} -> {:error, msg}
      {:error, e} when is_exception(e) -> {:error, Exception.message(e)}
      {:error, other} -> {:error, inspect(other)}
    end
  end

  defp q!(pid, sql, params) do
    case q(pid, sql, params) do
      {:ok, rows} -> rows
      {:error, reason} -> raise RuntimeError, reason
    end
  end

  @ts "to_char(%s AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS\"Z\"')"
  defp ts(col), do: String.replace(@ts, "%s", col)

  defp database(pid) do
    [[now, version, size]] =
      q!(
        pid,
        "SELECT #{ts("now()")}, current_setting('server_version'), pg_database_size(current_database())",
        []
      )

    %{now: now, server_version: version, size_mb: div(size, 1_048_576)}
  end

  defp payload_sql(:none), do: {"NULL::text", "0"}
  defp payload_sql(:full), do: {"left(e.data::text, 4000)", "length(e.data::text)"}
  defp payload_sql(_), do: {"left(e.data::text, 300)", "length(e.data::text)"}

  defp tail(pid, schema, head, opts) do
    n = Map.get(opts, :events, 60)
    {payload, len} = payload_sql(Map.get(opts, :payloads, :clipped))

    rows =
      q!(
        pid,
        """
        SELECT #{ts("e.created_at")}, e.event_type, s.stream_uuid, #{payload}, #{len},
               extract(epoch FROM now() - e.created_at)::bigint
        FROM #{schema}.stream_events se
        JOIN #{schema}.events e ON e.event_id = se.event_id
        JOIN #{schema}.streams s ON s.stream_id = se.original_stream_id
        WHERE se.stream_id = 0 AND se.stream_version > $1
        ORDER BY se.stream_version DESC
        """,
        [max(head - n, 0)]
      )

    events =
      Enum.map(rows, fn [at, type, stream, data, len, _age] ->
        %{at: at, type: type, stream: stream, data: clip_mark(data, len)}
      end)

    last_age =
      case rows do
        [[_, _, _, _, _, age] | _] -> age
        [] -> nil
      end

    %{requested: n, returned: length(events), last_event_age_s: last_age, events: events}
  end

  defp clip_mark(nil, _), do: nil

  defp clip_mark(data, len) when is_integer(len) do
    shown = String.length(data)
    if len > shown, do: data <> " ...(+#{len - shown} chars)", else: data
  end

  defp clip_mark(data, _), do: data

  defp window(pid, schema, head, opts) do
    w = Map.get(opts, :window, 20_000)
    from = max(head - w, 0)

    rows =
      q!(
        pid,
        """
        SELECT e.event_type, count(*),
               count(*) FILTER (WHERE e.created_at > now() - interval '1 hour'),
               count(*) FILTER (WHERE e.created_at > now() - interval '24 hours'),
               #{ts("max(e.created_at)")}
        FROM #{schema}.stream_events se
        JOIN #{schema}.events e ON e.event_id = se.event_id
        WHERE se.stream_id = 0 AND se.stream_version > $1
        GROUP BY e.event_type ORDER BY 2 DESC
        """,
        [from]
      )

    [[first, last, n]] =
      q!(
        pid,
        """
        SELECT #{ts("min(e.created_at)")}, #{ts("max(e.created_at)")}, count(*)
        FROM #{schema}.stream_events se JOIN #{schema}.events e ON e.event_id = se.event_id
        WHERE se.stream_id = 0 AND se.stream_version > $1
        """,
        [from]
      )

    %{
      events_covered: n,
      requested: w,
      from: first,
      to: last,
      types: length(rows),
      by_type:
        Enum.map(rows, fn [t, c, hour, day, last_at] ->
          %{type: t, count: c, last_hour: hour, last_24h: day, last_at: last_at}
        end)
    }
  end

  defp errors(pid, schema, head, profile, opts) do
    w = Map.get(opts, :window, 20_000)
    from = max(head - w, 0)
    pattern = Map.get(profile, "error_event_pattern", "error|fail")
    exclude = Map.get(profile, "error_event_exclude") || "^$"
    {payload, len} = payload_sql(Map.get(opts, :payloads, :clipped))

    samples =
      q!(
        pid,
        """
        SELECT #{ts("e.created_at")}, e.event_type, s.stream_uuid, #{payload}, #{len}
        FROM #{schema}.stream_events se
        JOIN #{schema}.events e ON e.event_id = se.event_id
        JOIN #{schema}.streams s ON s.stream_id = se.original_stream_id
        WHERE se.stream_id = 0 AND se.stream_version > $1 AND e.event_type ~* $2 AND NOT (e.event_type ~* $3)
        ORDER BY se.stream_version DESC LIMIT #{@error_samples}
        """,
        [from, pattern, exclude]
      )

    %{
      pattern: pattern,
      exclude: exclude,
      samples:
        Enum.map(samples, fn [at, type, stream, data, len] ->
          %{at: at, type: type, stream: stream, data: clip_mark(data, len)}
        end)
    }
  end

  defp open_jobs(pid, schema, profile) do
    prefix = Map.get(profile, "job_stream_prefix", "job:")

    like =
      (prefix
       |> String.replace("\\", "\\\\")
       |> String.replace("%", "\\%")
       |> String.replace("_", "\\_")) <> "%"

    opening = Map.get(profile, "job_open_events", [])
    terminal = Map.get(profile, "job_terminal_events", [])

    rows =
      q!(
        pid,
        """
        WITH recent AS (
          SELECT stream_id, stream_uuid, created_at FROM #{schema}.streams
          WHERE stream_uuid LIKE $1 ORDER BY stream_id DESC LIMIT #{@job_scan}
        ), ev AS (
          SELECT r.stream_id, r.stream_uuid, r.created_at AS opened_at,
                 bool_or(e.event_type = ANY($2::text[])) AS opened,
                 bool_or(e.event_type = ANY($3::text[])) AS closed,
                 max(e.created_at) AS last_at, count(*) AS n
          FROM recent r
          JOIN #{schema}.stream_events se ON se.stream_id = r.stream_id
          JOIN #{schema}.events e ON e.event_id = se.event_id
          GROUP BY 1, 2, 3
        )
        SELECT stream_uuid, #{ts("opened_at")}, #{ts("last_at")}, n,
               extract(epoch FROM now() - last_at)::bigint,
               extract(epoch FROM now() - opened_at)::bigint,
               (SELECT e.event_type FROM #{schema}.stream_events se JOIN #{schema}.events e ON e.event_id = se.event_id
                 WHERE se.stream_id = ev.stream_id ORDER BY se.stream_version DESC LIMIT 1),
               (SELECT count(*) FROM ev WHERE opened), (SELECT count(*) FROM recent)
        FROM ev WHERE opened AND NOT closed ORDER BY last_at DESC
        """,
        [like, opening, terminal]
      )

    {opened_total, scanned} =
      case rows do
        [[_, _, _, _, _, _, _, o, s] | _] ->
          {o, s}

        [] ->
          [[o, s]] =
            q!(
              pid,
              """
              WITH recent AS (SELECT stream_id FROM #{schema}.streams WHERE stream_uuid LIKE $1 ORDER BY stream_id DESC LIMIT #{@job_scan})
              SELECT (SELECT count(DISTINCT r.stream_id) FROM recent r JOIN #{schema}.stream_events se ON se.stream_id = r.stream_id
                        JOIN #{schema}.events e ON e.event_id = se.event_id WHERE e.event_type = ANY($2::text[])),
                     (SELECT count(*) FROM recent)
              """,
              [like, opening]
            )

          {o, s}
      end

    %{
      prefix: prefix,
      streams_scanned: scanned,
      scan_limit: @job_scan,
      opened: opened_total,
      open_unclosed: length(rows),
      shown: min(length(rows), @open_jobs_shown),
      jobs:
        rows
        |> Enum.take(@open_jobs_shown)
        |> Enum.map(fn [stream, opened_at, last_at, n, age, opened_age, last_type, _, _] ->
          %{
            stream: stream,
            opened_at: opened_at,
            last_at: last_at,
            events: n,
            silent_s: age,
            opened_age_s: opened_age,
            last_event: last_type
          }
        end)
    }
  end
end
