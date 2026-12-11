# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.GapEvent do
  @moduledoc """
  Defines the struct for a single gap event, a record that an actor's behavior or guidance
  fell short, as used in the self-improvement loop. Each event names the affected actor, one
  of nine gap types, a low or high severity, the detecting actor and optional job, and
  supporting evidence, with an optional section reference and proposed fix. The module builds
  events with defaults for severity, evidence and timestamp, and converts them to a
  string-keyed map for serialization. It does not detect gaps or store events itself.
  - new/1 builds an event from a map; actor_id, gap_type and detecting_actor are required.
  - to_payload/1 converts gap_type and severity to strings, kind to a string, and the
    timestamp to ISO 8601.
  """

  @type gap_type ::
          :execution_failure
          | :guidance_mismatch
          | :missing_coverage
          | :stale_reference
          | :repeated_failure
          | :guard_block
          | :degraded_principle
          | :unverified_completion
          | :contradicted_report

  @type severity :: :low | :high

  @type t :: %__MODULE__{
          actor_id: String.t(),
          gap_type: gap_type(),
          severity: severity(),
          detecting_actor: String.t(),
          detecting_job: String.t() | nil,
          evidence: String.t(),
          section: String.t() | nil,
          proposed_fix: String.t() | nil,
          kind: atom() | String.t() | nil,
          timestamp: DateTime.t()
        }

  defstruct [
    :actor_id,
    :gap_type,
    :severity,
    :detecting_actor,
    :detecting_job,
    :evidence,
    :section,
    :proposed_fix,
    :kind,
    timestamp: nil
  ]

  @spec new(map()) :: t()
  def new(attrs) when is_map(attrs) do
    %__MODULE__{
      actor_id: Map.fetch!(attrs, :actor_id),
      gap_type: Map.fetch!(attrs, :gap_type),
      severity: Map.get(attrs, :severity, :low),
      detecting_actor: Map.fetch!(attrs, :detecting_actor),
      detecting_job: Map.get(attrs, :detecting_job),
      evidence: Map.get(attrs, :evidence, ""),
      section: Map.get(attrs, :section),
      proposed_fix: Map.get(attrs, :proposed_fix),
      kind: Map.get(attrs, :kind),
      timestamp: Map.get(attrs, :timestamp, DateTime.utc_now())
    }
  end

  @spec to_payload(t()) :: map()
  def to_payload(%__MODULE__{} = e) do
    %{
      actor_id: e.actor_id,
      gap_type: Atom.to_string(e.gap_type),
      severity: Atom.to_string(e.severity),
      detecting_actor: e.detecting_actor,
      detecting_job: e.detecting_job,
      evidence: e.evidence,
      section: e.section,
      proposed_fix: e.proposed_fix,
      kind: e.kind && to_string(e.kind),
      timestamp: e.timestamp && DateTime.to_iso8601(e.timestamp)
    }
  end
end
