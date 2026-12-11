# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.AuditReports do
  @moduledoc """
  Read-only tool that gives agents access to published audit reports. It declares
  governance_read reach and dispatches on the "action" key. The list action returns report
  summaries, newest first, up to a limit (default 10, capped at 50), with the fields id, kind,
  scope, verdict, basis, published_at and summary. The get action fetches one report by id and
  removes the positions and evidence_ids fields before returning it. A missing or unknown
  action, or a get without an id, returns a schema error, and an unknown id returns an
  execution error. Report storage is delegated to Crane.Auditor.Reports, and this module does
  not write or modify reports.
  - list: newest reports first, with a limit capped at 50
  - get: one report by id, with positions and evidence_ids removed
  """

  @behaviour Crane.Tool
  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:governance_read], key: ["action"])
  end

  alias Crane.Auditor.Reports

  @impl true
  def describe do
    %{
      name: "audit_reports",
      capabilities: ["audit-reports", "audit-findings", "oversight-findings"],
      description:
        "Read published audit reports: action=list (newest first) or action=get with id. Read-only.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "list | get",
          default: nil
        },
        %{
          name: "id",
          type: "string",
          required: false,
          description: "report id (for get)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "list"} = params) do
    limit = Map.get(params, "limit", 10)

    reports =
      Reports.list()
      |> Enum.take(if(is_integer(limit) and limit > 0, do: min(limit, 50), else: 10))
      |> Enum.map(
        &Map.take(&1, ["id", "kind", "scope", "verdict", "basis", "published_at", "summary"])
      )

    {:ok, %{count: length(reports), reports: reports}}
  end

  def execute(%{"action" => "get", "id" => id}) when is_binary(id) do
    case Reports.get(id) do
      nil -> {:error, :execution, "no audit report #{id}"}
      report -> {:ok, Map.drop(report, ["positions", "evidence_ids"])}
    end
  end

  def execute(%{"action" => "get"}), do: {:error, :schema, "get requires 'id'"}

  def execute(%{"action" => other}) when is_binary(other),
    do: {:error, :schema, "action must be list or get; got #{inspect(other)}"}

  def execute(_), do: {:error, :schema, "requires 'action' (list | get)"}
end
