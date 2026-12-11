# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.BootstrapScan do
  @moduledoc """
  Tool module that exposes the first-run bootstrap scan as the bootstrap_scan tool. It takes
  an action parameter and dispatches to Crane.Bootstrap to inventory the system's actors,
  tools, channels, initiatives, planes, and budget, detect mechanical gaps, produce onboarding
  questions, or run kickstart. Only kickstart writes, creating drafting initiatives and
  curiosity topics for detected gaps. The manifest declares board_write and operator_surface
  reach and notes that the tool is operator-initiated by design.
  - inventory: returns the output of Bootstrap.inventory/0
  - gaps: returns the detected gaps and their count
  - onboarding: returns onboarding questions derived from the inventory
  - kickstart: accepts mode (current or generic), limit (positive integer, default 5), and
    created_by (falls back to the calling actor id, then 'bootstrap')
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:board_write, :operator_surface],
      note:
        "first-run inventory/kickstart: operator-initiated by design (Engineer-direct), which is what keeps it off autonomous channels even though its writes are :drafting-only"
    )
  end

  alias Crane.Bootstrap

  @impl true
  def describe do
    %{
      name: "bootstrap_scan",
      capabilities: ["self-inventory", "gap-detection", "system-kickstart"],
      description:
        "First-run bootstrap: inventory what the system has (actors/tools/channels/" <>
          "initiatives/planes/budget), detect mechanical gaps, and — with action=kickstart — " <>
          "turn each gap into a real drafting initiative plus a curiosity topic. Use " <>
          "action=inventory or action=gaps first; kickstart writes.",
      params: [
        %{
          name: "action",
          type: "string",
          required: true,
          description: "inventory | gaps | kickstart | onboarding",
          default: nil
        },
        %{
          name: "mode",
          type: "string",
          required: false,
          description:
            "for kickstart: current (default) | generic (also attaches user-onboarding questions)",
          default: "current"
        },
        %{
          name: "limit",
          type: "integer",
          required: false,
          description: "for kickstart: max initiatives created this run",
          default: 5
        },
        %{
          name: "created_by",
          type: "string",
          required: false,
          description: "your actor id (defaults to the job's actor, else 'bootstrap')",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"action" => "inventory"}), do: {:ok, Bootstrap.inventory()}

  def execute(%{"action" => "gaps"}) do
    gaps = Bootstrap.detect_gaps()
    {:ok, %{gaps: gaps, count: length(gaps)}}
  end

  def execute(%{"action" => "onboarding"}) do
    {:ok, %{questions: Bootstrap.onboarding_questions(Bootstrap.inventory())}}
  end

  def execute(%{"action" => "kickstart"} = params) do
    mode =
      case Map.get(params, "mode", "current") do
        "generic" -> :generic
        _ -> :current
      end

    limit =
      case Map.get(params, "limit", 5) do
        n when is_integer(n) and n > 0 ->
          n

        s when is_binary(s) ->
          case Integer.parse(s) do
            {n, ""} when n > 0 -> n
            _ -> 5
          end

        _ ->
          5
      end

    created_by =
      case Map.get(params, "created_by") || Map.get(params, "__actor_id__") do
        v when is_binary(v) and v != "" -> v
        _ -> "bootstrap"
      end

    {:ok, Bootstrap.kickstart(created_by: created_by, limit: limit, mode: mode)}
  end

  def execute(%{"action" => action}),
    do:
      {:error, :schema, "unknown action '#{action}'. Use: inventory, gaps, kickstart, onboarding"}

  def execute(_), do: {:error, :schema, "missing required param: action"}
end
