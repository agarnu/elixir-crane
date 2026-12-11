# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.Store do
  @moduledoc """
  Stores auditor session records and reports on disk under a configurable root directory. Each
  session's records are kept in a JSON Lines file, and an ISO 8601 timestamp is added to each
  record when it has none. Reports are written as a JSON file and a Markdown file in a reports
  subdirectory. Identifiers are reduced to letters, digits, underscores, dots, and hyphens
  before they become file names. Write failures are logged as warnings and returned as error
  tuples rather than raised.
  - root/0 returns the base directory, read from the :auditor_path application key.
  - session_path/1 and reports_dir/0 build the file locations.
  - append/2 adds one record to a session's file.
  - read/1 returns the parsed records for a session.
  - write_report/3 writes the report JSON and Markdown files.
  """

  require Logger

  @default_path "/data/auditor"

  def root, do: Application.get_env(:crane, :auditor_path, @default_path)

  def session_path(session_id), do: Path.join([root(), "sessions", safe(session_id) <> ".jsonl"])

  def reports_dir, do: Path.join(root(), "reports")

  @spec append(String.t(), map()) :: :ok | {:error, term()}
  def append(session_id, record) when is_binary(session_id) and is_map(record) do
    path = session_path(session_id)
    File.mkdir_p!(Path.dirname(path))

    line =
      record
      |> Map.put_new(:at, DateTime.to_iso8601(DateTime.utc_now()))
      |> Crane.JsonSafe.encode!()

    File.write(path, line <> "\n", [:append])
  rescue
    e ->
      Logger.warning(
        "[auditor] private store append failed for #{session_id}: #{Exception.message(e)}"
      )

      {:error, Exception.message(e)}
  end

  @spec read(String.t()) :: [map()]
  def read(session_id) do
    Crane.Jsonl.rows(session_path(session_id), tag: "auditor_store.read")
  end

  @spec write_report(String.t(), map(), String.t()) :: :ok | {:error, term()}
  def write_report(report_id, json_map, markdown) do
    dir = reports_dir()
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, safe(report_id) <> ".json"), Crane.JsonSafe.encode!(json_map))
    File.write!(Path.join(dir, safe(report_id) <> ".md"), markdown)
    :ok
  rescue
    e ->
      Logger.warning("[auditor] report write failed for #{report_id}: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp safe(id), do: String.replace(to_string(id), ~r/[^A-Za-z0-9_.-]/, "_")
end
