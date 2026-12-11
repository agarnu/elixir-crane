# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ReviewStanding do
  @void_grades ~w(ungrounded restatement harmful blocked no-run)

  @moduledoc false

  @type order :: :newest_first | :oldest_first

  @spec void_grades() :: [String.t()]
  def void_grades, do: @void_grades

  @spec void_grade?(term()) :: boolean()
  def void_grade?(nil), do: false

  def void_grade?(grade),
    do: grade |> to_string() |> String.downcase() |> then(&(&1 in @void_grades))

  @spec latest_grades([map()], order()) :: %{String.t() => String.t()}
  def latest_grades(events, order)
      when is_list(events) and order in [:newest_first, :oldest_first] do
    oldest_first = if order == :newest_first, do: Enum.reverse(events), else: events

    for %{type: "cycle_reviewed", payload: %{"job_id" => job, "grade" => grade}} <- oldest_first,
        is_binary(job),
        into: %{},
        do: {job, to_string(grade)}
  end

  @spec voided_jobs([map()], order()) :: %{String.t() => String.t()}
  def voided_jobs(events, order) do
    events |> latest_grades(order) |> Map.filter(fn {_job, grade} -> void_grade?(grade) end)
  end

  @spec drop_voided_syncs([map()], map()) :: [map()]
  def drop_voided_syncs(events, voided) when map_size(voided) == 0, do: events

  def drop_voided_syncs(events, voided) do
    Enum.reject(events, fn
      %{type: "topic_updated", payload: %{"job_id" => job}} when is_binary(job) ->
        Map.has_key?(voided, job)

      _ ->
        false
    end)
  end
end
