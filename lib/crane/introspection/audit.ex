# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Introspection.Audit do
  @moduledoc """
  Audits which GenServer modules expose introspection and which are deliberately excluded. A
  module is a candidate when it is a GenServer and exports a read-style function such as
  status, state, stats, snapshot, summary, info, health, or list with arity 0. The audit
  reports each candidate as declared, exempt, or gap, and it checks that each subject's
  observed reach stays within the read-only reach kinds.
  - sweep/0 returns candidate modules that have neither an introspection declaration nor an
    exemption.
  - report/0 returns every candidate with its status and detail.
  - exempt/0 returns the exemption map, with the reason each module is excluded.
  - read_only_reach/0 returns the reach kinds treated as read-only.
  - reach_gaps/0 returns subjects whose reach goes beyond read-only kinds or cannot be
    observed.
  """

  alias Crane.Introspection
  alias Crane.Tool.ReachAudit

  @read_names ~w(status state stats snapshot summary info health list)a
  @read_only_reach [:registry_read, :runtime_state_read]
  @exempt %{
    Crane.Governance.PipelineServer =>
      "governance content — read via the governance_board tool (:governance_read)",
    Crane.Planes => "governance content — read via the governance_board tool (:governance_read)",
    Crane.Initiatives =>
      "governance content — read via the governance_board tool (:governance_read)",
    Crane.GroupsServer =>
      "governance content — read via the governance_board tool (:governance_read)",
    Crane.Orchestrator.WatchSeat =>
      "the watch's own posture (blind or not) is not for the actors it watches -- read its watch_heartbeat rows",
    Crane.Auditor.Reports => "audit content — read via the audit_reports tool (:governance_read)",
    Crane.Auditor.Docket =>
      "audit content (acts awaiting ratification) — the auditor layer's own surface",
    Crane.Auditor.Budget =>
      "the auditor's reserved call breaker — auditor-layer posture, independent of the audited system",
    Crane.Auditor.Freeze =>
      "the auditor's system-wide pause — auditor-layer posture, independent of the audited system",
    Crane.Auditor.Scheduler =>
      "the auditor's programmed cadence — auditor-layer posture, independent of the audited system",
    Crane.Evolution.Session =>
      "evolution session schedule and record — read via GET /improvement/evolution/status and its daily report",
    Crane.Evolution.Ledger =>
      "evolution change ledger — read via the evolve tool's list/status and GET /evolution/changes[/:id]"
  }

  @spec sweep() :: [module()]
  def sweep do
    Introspection.modules() |> Enum.filter(&gap?/1) |> Enum.sort()
  end

  @spec report() :: [
          %{module: module(), status: :declared | :exempt | :gap, detail: String.t() | nil}
        ]
  def report do
    Introspection.modules()
    |> Enum.filter(&candidate?/1)
    |> Enum.sort()
    |> Enum.map(fn module ->
      cond do
        Introspection.implements?(module) ->
          %{module: module, status: :declared, detail: module.introspect_subject().name}

        Map.has_key?(@exempt, module) ->
          %{module: module, status: :exempt, detail: Map.fetch!(@exempt, module)}

        true ->
          %{module: module, status: :gap, detail: nil}
      end
    end)
  end

  @spec candidate?(module()) :: boolean()
  def candidate?(module) do
    GenServer in Introspection.behaviours(module) and
      Enum.any?(@read_names, &function_exported?(module, &1, 0))
  end

  @spec gap?(module()) :: boolean()
  def gap?(module) do
    candidate?(module) and not Introspection.implements?(module) and
      not Map.has_key?(@exempt, module)
  end

  @spec exempt() :: %{module() => String.t()}
  def exempt, do: @exempt

  @spec read_only_reach() :: [atom()]
  def read_only_reach, do: @read_only_reach

  @spec reach_gaps() :: [{module(), term()}]
  def reach_gaps do
    Introspection.subjects()
    |> Enum.map(& &1.module)
    |> Enum.flat_map(fn module ->
      case ReachAudit.observe(module, only: [{:introspect, 0}]) do
        {:ok, %{reach: reach, unmapped: unmapped}} ->
          case {reach -- @read_only_reach, unmapped} do
            {[], []} -> []
            {extra, []} -> [{module, {:undeclared_reach, extra}}]
            {extra, un} -> [{module, {:undeclared_reach, extra, :unmapped, un}}]
          end

        {:error, reason} ->
          [{module, {:unobservable, reason}}]
      end
    end)
  end
end
