# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiment.Stats do
  @moduledoc """
  Statistical helpers for comparing outcome samples in experiments. The module provides
  descriptive summaries (median and mean), a Mann-Whitney U test with tie correction for two
  numeric samples, and a pooled two-proportion z-test for success counts. It also computes a
  detectable-share figure from a rate and a sample size. Test results use a two-sided p-value
  from a normal approximation, and empty inputs or zero denominators return nil.
  - median/1 and mean/1 return nil for an empty list.
  - mann_whitney/2 returns a map with u, z, and p, and p is 1.0 when the variance is not
    positive.
  - two_proportions/4 takes successes and trials for each group and returns a map with z and
    p.
  - detectable_share/2 returns 2.8 times the standard error of a proportion p over n trials.
  """

  @spec median([number()]) :: number() | nil
  def median([]), do: nil

  def median(values) when is_list(values) do
    sorted = Enum.sort(values)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1 do
      Enum.at(sorted, mid)
    else
      (Enum.at(sorted, mid - 1) + Enum.at(sorted, mid)) / 2
    end
  end

  @spec mean([number()]) :: float() | nil
  def mean([]), do: nil
  def mean(values) when is_list(values), do: Enum.sum(values) / length(values)

  @spec mann_whitney([number()], [number()]) :: %{u: float(), z: float(), p: float()} | nil
  def mann_whitney([], _), do: nil
  def mann_whitney(_, []), do: nil

  def mann_whitney(x, y) when is_list(x) and is_list(y) do
    n1 = length(x)
    n2 = length(y)
    n = n1 + n2

    tagged = Enum.sort_by(Enum.map(x, &{&1, 0}) ++ Enum.map(y, &{&1, 1}), &elem(&1, 0))

    {rank_sum_x, tie_term, _} =
      tagged
      |> Enum.chunk_by(&elem(&1, 0))
      |> Enum.reduce({0.0, 0, 0}, fn run, {rx, ties, seen} ->
        t = length(run)
        rank = seen + (t + 1) / 2
        in_x = Enum.count(run, fn {_, g} -> g == 0 end)
        {rx + rank * in_x, ties + (t * t * t - t), seen + t}
      end)

    u = rank_sum_x - n1 * (n1 + 1) / 2
    mu = n1 * n2 / 2
    variance = n1 * n2 / 12 * (n + 1 - tie_term / (n * (n - 1)))

    if variance <= 0 do
      %{u: u, z: 0.0, p: 1.0}
    else
      z = (u - mu) / :math.sqrt(variance)
      %{u: u, z: z, p: two_sided(z)}
    end
  end

  @spec two_proportions(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          %{z: float(), p: float()} | nil
  def two_proportions(_, 0, _, _), do: nil
  def two_proportions(_, _, _, 0), do: nil

  def two_proportions(k1, n1, k2, n2) do
    pooled = (k1 + k2) / (n1 + n2)
    variance = pooled * (1 - pooled) * (1 / n1 + 1 / n2)

    if variance <= 0 do
      %{z: 0.0, p: 1.0}
    else
      z = (k1 / n1 - k2 / n2) / :math.sqrt(variance)
      %{z: z, p: two_sided(z)}
    end
  end

  @spec detectable_share(number(), non_neg_integer()) :: float() | nil
  def detectable_share(_, 0), do: nil

  def detectable_share(p, n) when is_number(p) and is_integer(n) and n > 0,
    do: 2.8 * :math.sqrt(2 * p * (1 - p) / n)

  defp two_sided(z), do: 2 * (1 - 0.5 * (1 + :math.erf(abs(z) / :math.sqrt(2))))
end
