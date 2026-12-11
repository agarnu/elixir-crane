# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Initiative do
  @moduledoc """
  Defines the initiative record, a structured container for a goal and its working state. It
  holds the status, summary, decisions, open questions, constraints, history, related job ids,
  and an optional channel. The allowed statuses are drafting, active, paused, completed, and
  abandoned, and unrecognised status strings are parsed as drafting. Records are built either
  from new attributes, which assign a generated id and UTC timestamps, or from a string-keyed
  map such as decoded JSON.
  - statuses/0 and valid_status?/1 expose the allowed status values.
  - new/1 builds a drafting initiative from attributes and requires :goal.
  - from_json_map/1 rebuilds an initiative from string-keyed data.
  - iso_now/0 returns the current UTC time in ISO 8601 format.
  """

  @statuses [:drafting, :active, :paused, :completed, :abandoned]

  @derive Jason.Encoder
  defstruct id: nil,
            status: :drafting,
            goal: nil,
            summary: "",
            decisions: [],
            open_questions: [],
            constraints: [],
            history: [],
            related_jobs: [],
            channel: nil,
            created_at: nil,
            updated_at: nil

  @type status :: :drafting | :active | :paused | :completed | :abandoned

  @type t :: %__MODULE__{
          id: String.t(),
          status: status(),
          goal: String.t(),
          summary: String.t(),
          decisions: [map()],
          open_questions: [map()],
          constraints: [String.t()],
          history: [map()],
          related_jobs: [String.t()],
          channel: String.t() | nil,
          created_at: String.t(),
          updated_at: String.t()
        }

  @spec statuses() :: [status()]
  def statuses, do: @statuses

  @spec valid_status?(term()) :: boolean()
  def valid_status?(status), do: status in @statuses

  @spec new(map()) :: t()
  def new(attrs) when is_map(attrs) do
    now = iso_now()

    %__MODULE__{
      id: Map.get(attrs, :id) || generate_id(),
      status: :drafting,
      goal: Map.fetch!(attrs, :goal),
      summary: Map.get(attrs, :summary, ""),
      decisions: [],
      open_questions: [],
      constraints: Map.get(attrs, :constraints, []),
      history: [],
      related_jobs: [],
      channel: Map.get(attrs, :channel),
      created_at: now,
      updated_at: now
    }
  end

  @spec from_json_map(map()) :: t()
  def from_json_map(map) when is_map(map) do
    %__MODULE__{
      id: Map.get(map, "id"),
      status: parse_status(Map.get(map, "status")),
      goal: Map.get(map, "goal"),
      summary: Map.get(map, "summary", ""),
      decisions: Map.get(map, "decisions", []),
      open_questions: Map.get(map, "open_questions", []),
      constraints: Map.get(map, "constraints", []),
      history: Map.get(map, "history", []),
      related_jobs: Map.get(map, "related_jobs", []),
      channel: Map.get(map, "channel"),
      created_at: Map.get(map, "created_at"),
      updated_at: Map.get(map, "updated_at")
    }
  end

  @doc false
  @spec iso_now() :: String.t()
  def iso_now, do: DateTime.to_iso8601(DateTime.utc_now())

  defp generate_id, do: "initiative-#{System.unique_integer([:positive, :monotonic])}"

  defp parse_status("drafting"), do: :drafting
  defp parse_status("active"), do: :active
  defp parse_status("paused"), do: :paused
  defp parse_status("completed"), do: :completed
  defp parse_status("abandoned"), do: :abandoned
  defp parse_status(_other), do: :drafting
end
