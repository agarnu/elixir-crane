# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ReportProgress do
  @moduledoc """
  Provides the report_progress tool, which lets a running job record that a significant phase
  has completed. Each successful call appends one progress_milestone event to the job's event
  log stream and returns a recorded confirmation. The tool's declared reach is limited to that
  single event-log append and adds no other capability.
  - manifest/0 declares the reach as eventlog_append only.
  - describe/0 publishes the tool name, capabilities, and parameter schema.
  - execute/1 requires a non-blank note and the job id injected by the tool runner; a blank
    note returns a schema error.
  - The optional stage and artifact values are included in the event and the reply only when
    they are non-empty.
  """

  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:eventlog_append],
      note: "one progress_milestone append and return; no new reach of any kind"
    )
  end

  require Logger

  @impl true
  def describe do
    %{
      name: "report_progress",
      capabilities: ["progress-report", "phase-completion-update"],
      description:
        "Declare that a major phase of a multi-phase task has completed. " <>
          "Call after completing a significant stage (e.g. outline generated, " <>
          "file delivered, analysis finished) — not after routine steps like " <>
          "file reads or intermediate lookups. The requester may receive these " <>
          "as progress updates.",
      params: [
        %{
          name: "note",
          type: "string",
          required: true,
          description:
            "one short sentence describing what was accomplished, written " <>
              "for the requester (e.g. 'Summary drafted: 3 sections, " <>
              "sources linked')",
          default: nil
        },
        %{
          name: "stage",
          type: "string",
          required: false,
          description:
            "optional phase label (e.g. 'plot', 'draft'); 'plan' = send now as your plan, only if needed or asked",
          default: nil
        },
        %{
          name: "artifact",
          type: "string",
          required: false,
          description:
            "optional reference to a produced artifact: file path, " <>
              "job id, or URL",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "note" => note} = params)
      when is_binary(note) do
    if String.trim(note) == "" do
      {:error, :schema, "note cannot be empty"}
    else
      stage = params["stage"]
      artifact = params["artifact"]

      event_payload =
        %{note: note}
        |> maybe_put(:stage, stage)
        |> maybe_put(:artifact, artifact)

      Crane.EventLog.append("job:#{job_id}", "progress_milestone", event_payload)

      {:ok,
       %{recorded: true, note: note}
       |> maybe_put(:stage, stage)
       |> maybe_put(:artifact, artifact)}
    end
  end

  def execute(%{"note" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_),
    do: {:error, :schema, "missing required param: note (string)"}

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, val), do: Map.put(map, key, val)
end
