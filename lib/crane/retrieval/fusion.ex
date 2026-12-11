# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Retrieval.Fusion do
  @moduledoc """
  Combines several ranked lists of identifiers into one ranking using reciprocal rank fusion.
  Each identifier's score is the sum of 1 divided by (k plus its 1-based position) across
  every list it appears in, with k defaulting to 60. The module handles only this scoring
  arithmetic and does not interpret what the identifiers refer to. Lists can be combined
  unweighted, or with a per-list weight that multiplies each contribution.
  - rrf/2 returns a map from identifier to fused score.
  - rrf_ranked/2 returns the same scores as a list sorted by descending score.
  - rrf_weighted_ranked/2 takes {weight, list} pairs and returns the weighted scores sorted by
    descending score.
  """

  @default_k 60

  @spec rrf([[term()]], pos_integer()) :: %{term() => float()}
  def rrf(ranked_lists, k \\ @default_k) when is_list(ranked_lists) and k > 0 do
    Enum.reduce(ranked_lists, %{}, fn list, acc ->
      list
      |> Enum.with_index(1)
      |> Enum.reduce(acc, fn {id, rank}, inner ->
        Map.update(inner, id, 1 / (k + rank), &(&1 + 1 / (k + rank)))
      end)
    end)
  end

  @spec rrf_weighted_ranked([{number(), [term()]}], pos_integer()) :: [{term(), float()}]
  def rrf_weighted_ranked(weighted_lists, k \\ @default_k) when k > 0 do
    weighted_lists
    |> Enum.reduce(%{}, fn {w, list}, acc ->
      list
      |> Enum.with_index(1)
      |> Enum.reduce(acc, fn {id, rank}, inner ->
        Map.update(inner, id, w / (k + rank), &(&1 + w / (k + rank)))
      end)
    end)
    |> Enum.sort_by(fn {_id, score} -> -score end)
  end

  @spec rrf_ranked([[term()]], pos_integer()) :: [{term(), float()}]
  def rrf_ranked(ranked_lists, k \\ @default_k) do
    ranked_lists
    |> rrf(k)
    |> Enum.sort_by(fn {_id, score} -> -score end)
  end
end
