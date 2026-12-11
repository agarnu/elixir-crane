# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ReportGap do
  @moduledoc """
  Exposes the report_gap tool, which lets an actor record a mismatch between its soul.md
  guidance and observed behavior. It checks that actor_id and evidence are non-empty strings,
  normalizes gap_type, and passes the report to GapDetector.detect/1, which appends a
  gap_detected event at low severity. It does not change any guidance; a recorded gap only
  leads to action through the separate sweep that flags actors after repeated gaps.
  - execute/1 requires the __job_id__ value injected by the tool runner and returns schema or
    execution errors on failure.
  - gap_type accepts guidance_mismatch, missing_coverage, or stale_reference; any other value
    becomes guidance_mismatch.
  - Optional params are section and proposed_fix, and the detecting actor is taken from
    __actor_id__ when present.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:eventlog_append],
      note:
        "GapDetector.detect/1 appends gap_detected and returns; it patches nothing"
    )
  end

  alias Crane.Improvement.GapDetector
  require Logger

  @impl true
  def describe do
    %{
      name: "report_gap",
      capabilities: ["report-gap", "gap-detection"],
      description:
        "Report a guidance-reality mismatch: an actor's soul.md guidance " <>
          "doesn't match observed behavior. Use when you notice wrong parameters, " <>
          "stale references, or missing coverage in an actor's guidance.",
      params: [
        %{
          name: "actor_id",
          type: "string",
          required: true,
          description: "the actor whose soul.md has the gap",
          default: nil
        },
        %{
          name: "evidence",
          type: "string",
          required: true,
          description: "what you observed that contradicts the guidance",
          default: nil
        },
        %{
          name: "section",
          type: "string",
          required: false,
          description: "which soul.md section is wrong (e.g. '## Parameters')",
          default: nil
        },
        %{
          name: "proposed_fix",
          type: "string",
          required: false,
          description: "suggested fix for the guidance",
          default: nil
        },
        %{
          name: "gap_type",
          type: "string",
          required: false,
          description: "guidance_mismatch (default) | missing_coverage | stale_reference",
          default: "guidance_mismatch"
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "actor_id" => actor_id, "evidence" => evidence} = params)
      when is_binary(actor_id) and is_binary(evidence) do
    if String.trim(actor_id) == "" or String.trim(evidence) == "" do
      {:error, :schema, "actor_id and evidence cannot be empty"}
    else
      gap_type = parse_gap_type(Map.get(params, "gap_type", "guidance_mismatch"))

      try do
        event =
          GapDetector.detect(%{
            actor_id: actor_id,
            gap_type: gap_type,
            severity: :low,
            detecting_actor: Map.get(params, "__actor_id__", "unknown"),
            detecting_job: job_id,
            evidence: evidence,
            section: Map.get(params, "section"),
            proposed_fix: Map.get(params, "proposed_fix")
          })

        {:ok,
         %{
           reported: true,
           actor_id: actor_id,
           gap_type: gap_type,
           severity: event.severity,
           message:
             "Gap recorded for #{actor_id} in the improvement:gaps ledger. Nothing acts on one " <>
               "report: no soul is patched automatically, and the periodic system sweep flags " <>
               "an actor only after repeated gaps. If this needs fixing now, say so plainly in " <>
               "your reply (or notify the operator) — do not report it as being fixed."
         }}
      rescue
        e ->
          Logger.warning("[report_gap] gap detection failed: #{Exception.message(e)}")
          {:error, :execution, "gap detection failed: #{Exception.message(e)}"}
      end
    end
  end

  def execute(%{"actor_id" => _, "evidence" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_),
    do: {:error, :schema, "missing required params: actor_id (string), evidence (string)"}

  defp parse_gap_type("guidance_mismatch"), do: :guidance_mismatch
  defp parse_gap_type("missing_coverage"), do: :missing_coverage
  defp parse_gap_type("stale_reference"), do: :stale_reference
  defp parse_gap_type(_), do: :guidance_mismatch
end
