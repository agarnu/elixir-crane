# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Reflexion.PrincipleSources do
  @moduledoc """
  Records where each reflexion principle came from. Each principle id is linked to the job
  that produced it, along with that job's original request and final report, so a lesson can
  be traced back to its source. Entries are appended to a JSON Lines file whose location comes
  from application configuration, and when the file is read the latest entry for a principle
  id wins. Missing request and report text can be filled in from the job event store. Blank
  text is normalized to nil, and report text is cleaned of result wrappers and source claims.
  - put/4 appends a source row for a principle
  - all/0 reads the file into a map keyed by principle id
  - backfill/2 fills in missing rows from event store job streams
  - request_from_goal/1 and report_from_done/1 extract request and report text
  """

  require Logger

  alias Crane.Repo

  @spec path() :: String.t()
  def path do
    Application.get_env(:crane, :reflexion_sources_path) ||
      Path.join(
        Path.dirname(Crane.TrajectoryExtractor.principles_path()),
        "principle-sources.jsonl"
      )
  end

  @spec put(String.t(), String.t() | nil, String.t() | nil, String.t() | nil) ::
          :ok | {:error, term()}
  def put(principle_id, source_job, request, report) when is_binary(principle_id) do
    append([row(principle_id, source_job, request, report)])
  end

  def put(_, _, _, _), do: {:error, :no_principle_id}

  @spec all() :: %{String.t() => map()}
  def all do
    p = path()

    if File.exists?(p) do
      p
      |> File.stream!()
      |> Enum.reduce(%{}, fn line, acc ->
        case Jason.decode(line) do
          {:ok, %{"principle_id" => id} = r} when is_binary(id) -> Map.put(acc, id, r)
          _ -> acc
        end
      end)
    else
      %{}
    end
  rescue
    e ->
      Logger.warning("[principle_sources] read failed: #{Exception.message(e)}")
      %{}
  end

  @spec backfill([map()], keyword()) :: [map()]
  def backfill(principles, opts \\ []) do
    wanted =
      principles
      |> Enum.filter(&(is_binary(&1["principle_id"]) and is_binary(&1["source_job"])))
      |> Enum.uniq_by(& &1["principle_id"])

    jobs = wanted |> Enum.map(& &1["source_job"]) |> Enum.uniq()
    query = Keyword.get(opts, :query_fn, &query_jobs/1)

    case jobs != [] && query.(jobs) do
      {:ok, found} ->
        rows =
          Enum.map(wanted, fn p ->
            case Map.get(found, p["source_job"]) do
              %{} = f ->
                row(p["principle_id"], p["source_job"], f[:request], f[:report])
                |> Map.put("via", "event_store")

              nil ->
                row(p["principle_id"], p["source_job"], nil, nil)
                |> Map.merge(%{"via" => "event_store", "found" => false})
            end
          end)

        append(rows)
        rows

      _ ->
        []
    end
  rescue
    e ->
      Logger.warning("[principle_sources] backfill failed: #{Exception.message(e)}")
      []
  end

  defp row(id, job, request, report) do
    %{
      "principle_id" => id,
      "source_job" => job,
      "request" => blank_nil(request),
      "report" => blank_nil(report),
      "at" => DateTime.utc_now() |> DateTime.to_iso8601()
    }
  end

  defp blank_nil(t) when is_binary(t), do: if(String.trim(t) == "", do: nil, else: t)
  defp blank_nil(_), do: nil

  defp append([]), do: :ok

  defp append(rows) do
    p = path()
    File.mkdir_p!(Path.dirname(p))
    File.write(p, Enum.map(rows, &(Jason.encode!(&1) <> "\n")), [:append])
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp query_jobs(jobs) do
    sql = """
    SELECT substring(s.stream_uuid from 5), e.event_type,
           CASE WHEN e.event_type = 'job_asked' THEN e.data->>'goal' END,
           CASE WHEN e.event_type = 'done' THEN e.data->>'result' END
    FROM eventstore.events e
    JOIN eventstore.stream_events se ON se.event_id = e.event_id
    JOIN eventstore.streams s ON s.stream_id = se.stream_id
    WHERE s.stream_uuid = ANY($1)
      AND (e.event_type = 'job_asked' OR (e.event_type = 'done' AND e.data ? 'result'))
    ORDER BY e.created_at
    """

    case Repo.query(sql, [Enum.map(jobs, &("job:" <> &1))], timeout: 60_000) do
      {:ok, %{rows: rows}} -> {:ok, Enum.reduce(rows, %{}, &fold/2)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, reason}
  end

  @doc false
  def fold([job, "job_asked", goal, _], acc) when is_binary(goal) do
    Map.update(acc, job, %{request: request_from_goal(goal), report: nil}, fn
      %{request: nil} = f -> %{f | request: request_from_goal(goal)}
      f -> f
    end)
  end

  def fold([job, "done", _, result], acc) when is_binary(result) do
    Map.update(
      acc,
      job,
      %{request: nil, report: report_from_done(result)},
      &%{&1 | report: report_from_done(result)}
    )
  end

  def fold(_, acc), do: acc

  @spec request_from_goal(String.t() | nil) :: String.t() | nil
  def request_from_goal(goal) when is_binary(goal),
    do: blank_nil(Crane.Channels.Intake.original_message(goal))

  def request_from_goal(_), do: nil

  @spec report_from_done(String.t()) :: String.t() | nil
  def report_from_done(result) when is_binary(result) do
    text =
      case Regex.run(~r/result: "((?:[^"\\]|\\.)*)"/s, result) do
        [_, inner] -> unescape(inner)
        _ -> result
      end

    text |> Crane.SourceClaims.strip() |> blank_nil()
  end

  def report_from_done(_), do: nil

  defp unescape(s) do
    Regex.replace(~r/\\(.)/s, s, fn _, c ->
      case c do
        "n" -> "\n"
        "t" -> "\t"
        "r" -> "\r"
        other -> other
      end
    end)
  end
end
