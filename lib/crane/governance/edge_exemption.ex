# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.EdgeExemption do
  @moduledoc """
  Decides whether a request is exempt from governance checks because it is an interactive,
  top-level edge request. A channel counts as interactive when Crane.CostLedger classifies it
  as interactive priority, and any failure in that lookup is treated as not interactive. A
  request is an edge when its delegation depth is zero and it has no parent job, and any
  non-map descriptor is treated as an edge.

  - interactive?/1 checks the channel priority class.
  - edge?/1 checks delegation depth and parent job in a descriptor map.
  - exempt?/2 returns true only when both checks pass.
  - descriptor/1 extracts delegation_depth and parent_job from a payload, accepting atom or
    string keys.
  """

  @spec interactive?(String.t() | nil) :: boolean()
  def interactive?(channel) do
    Crane.CostLedger.classify_priority(channel) == :interactive
  rescue
    _ -> false
  catch
    _, _ -> false
  end

  @spec edge?(term()) :: boolean()
  def edge?(descriptor) when is_map(descriptor) do
    depth_zero?(get(descriptor, :delegation_depth)) and is_nil(get(descriptor, :parent_job))
  end

  def edge?(_), do: true

  @spec exempt?(String.t() | nil, term()) :: boolean()
  def exempt?(channel, descriptor \\ %{}) do
    interactive?(channel) and edge?(descriptor)
  end

  @spec descriptor(term()) :: %{
          delegation_depth: non_neg_integer() | nil,
          parent_job: String.t() | nil
        }
  def descriptor(payload) when is_map(payload) do
    %{delegation_depth: get(payload, :delegation_depth), parent_job: get(payload, :parent_job)}
  end

  def descriptor(_), do: %{delegation_depth: nil, parent_job: nil}

  defp depth_zero?(nil), do: true
  defp depth_zero?(0), do: true
  defp depth_zero?(d) when is_integer(d), do: false

  defp depth_zero?(d) when is_binary(d) do
    case Integer.parse(d) do
      {n, _} -> n == 0
      _ -> true
    end
  end

  defp depth_zero?(_), do: true

  defp get(map, key) do
    Map.get(map, key) || Map.get(map, to_string(key))
  end
end
