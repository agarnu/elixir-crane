# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Audit do
  @moduledoc """
  Appends structured audit records to per-channel newline-delimited JSON files. Each call to
  log/3 stamps a record with a UTC timestamp, the channel, and the event name, merges in any
  extra fields, and writes it as one JSON line. Records for the "engineer" channel go to a
  dedicated file, and every other channel gets a file named after the channel. The target
  directory comes from the application's :audit_path setting. If the file cannot be opened,
  the record is dropped and the failure is logged at debug level, and the function still
  returns :ok.
  - log/3 appends one record to the channel's file
  - :audit_path application config key sets the directory for audit files
  """
  require Logger

  @spec log(String.t(), String.t(), map()) :: :ok
  def log(channel, event, fields \\ %{}) do
    record =
      %{ts: DateTime.utc_now() |> DateTime.to_iso8601(), channel: channel, event: event}
      |> Map.merge(fields)

    path = Path.join(audit_dir(), audit_filename(channel))

    case File.open(path, [:append, :utf8]) do
      {:ok, fd} ->
        IO.write(fd, Jason.encode!(record) <> "\n")
        File.close(fd)

      {:error, reason} ->
        Logger.debug(
          "[audit] #{channel} mount unavailable (#{inspect(reason)}), record dropped: #{inspect(record)}"
        )
    end

    :ok
  end

  defp audit_filename("engineer"), do: "crane-engineer.ndjson"
  defp audit_filename(channel), do: "#{channel}.ndjson"

  defp audit_dir, do: Application.get_env(:crane, :audit_path, "/data/audit")
end
