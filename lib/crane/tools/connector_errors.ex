# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ConnectorErrors do
  @moduledoc """
  Tool that lets a job inspect external connector errors and record what was done about them.
  It reads the error records held by the connector error log, returning the full text of one
  error by id, or lists of recent or undecided errors, optionally filtered by connector. List
  entries carry the first 300 characters of the raw text and the total byte size. The decide
  action stores a decision (acted, ignored, or deleted) with an optional note, attributed to
  the calling job, and the manifest notes that it appends one event and one NDJSON line.
  - get: full record for an error_id, or a not-found error
  - recent: latest errors, with limit clamped to 1 through 50 (default 10)
  - undecided: errors that have no recorded decision
  - decide: records a decision for an error_id
  - connectors: lists the connectors known to the error log
  """
  @behaviour Crane.Tool

  alias Crane.Connectors.ErrorLog

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:eventlog_append],
      note:
        "reads the connector error records held in the BEAM; `decide` appends one event and one NDJSON line"
    )
  end

  @impl true
  def describe do
    %{
      name: "connector_errors",
      capabilities: ["connector-error-log", "external-error-inspection", "error-decision-record"],
      description:
        "Full text of an external error a tool result named by error_id (get), or a connector's recent/undecided ones; decide records what was done.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "get|recent|undecided|decide|connectors",
          default: nil
        },
        %{
          name: "error_id",
          type: "string",
          required: false,
          description: "cerr-… id",
          default: nil
        },
        %{
          name: "connector",
          type: "string",
          required: false,
          description: "vendor|telegram|llamacpp",
          default: nil
        },
        %{
          name: "decision",
          type: "string",
          required: false,
          description: "acted|ignored|deleted (+note)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "get", "error_id" => id}) when is_binary(id) do
    case ErrorLog.get(id) do
      nil ->
        {:error, :not_found,
         "no connector error record #{inspect(id)} — ids look like cerr-… and come from a tool result's error_id"}

      rec ->
        {:ok, ErrorLog.to_map(rec)}
    end
  end

  def execute(%{"action" => "recent"} = p) do
    n = p |> Map.get("limit", 10) |> clamp()
    rows = ErrorLog.recent(connector(p), n)

    {:ok,
     %{connector: connector(p) || "all", count: length(rows), errors: Enum.map(rows, &summary/1)}}
  end

  def execute(%{"action" => "undecided"} = p) do
    rows = ErrorLog.undecided(connector(p))

    {:ok,
     %{connector: connector(p) || "all", count: length(rows), errors: Enum.map(rows, &summary/1)}}
  end

  def execute(%{"action" => "connectors"}), do: {:ok, %{connectors: ErrorLog.connectors()}}

  def execute(%{"action" => "decide", "error_id" => id, "decision" => decision} = p)
      when is_binary(id) do
    by = Map.get(p, "__job_id__") || "unknown"

    case ErrorLog.decide(id, to_string(decision), by, Map.get(p, "note")) do
      :ok ->
        {:ok, %{error_id: id, decision: to_string(decision), by: by}}

      {:error, :unknown_id} ->
        {:error, :not_found, "no connector error record #{inspect(id)}"}

      {:error, :bad_decision} ->
        {:error, :schema, "decision must be one of #{Enum.join(ErrorLog.decisions(), " | ")}"}

      {:error, other} ->
        {:error, :execution, "could not record the decision: #{inspect(other)}"}
    end
  end

  def execute(%{"action" => "decide"}),
    do: {:error, :schema, "decide needs error_id and decision (acted | ignored | deleted)"}

  def execute(%{"action" => "get"}), do: {:error, :schema, "get needs error_id"}

  def execute(_),
    do: {:error, :schema, "action must be one of get | recent | undecided | decide | connectors"}

  defp connector(p) do
    case Map.get(p, "connector") do
      c when is_binary(c) and c != "" -> c
      _ -> nil
    end
  end

  defp clamp(n) when is_integer(n), do: n |> max(1) |> min(50)
  defp clamp(_), do: 10

  defp summary(rec) do
    %{
      "id" => rec.id,
      "connector" => rec.connector,
      "kind" => rec.kind,
      "at" => rec.at,
      "meta" => rec.meta,
      "decision" => rec.decision && rec.decision.decision,
      "raw_head" => String.slice(rec.raw, 0, 300),
      "raw_bytes" => byte_size(rec.raw) + rec.truncated_bytes
    }
  end
end
