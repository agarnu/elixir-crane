# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.StimulusLaw do
  @moduledoc """
  Stimulus accumulator with an adaptive firing threshold. It holds a stimulus level s and a
  threshold theta, along with a parameter map that falls back to built-in defaults. Support
  raises the level, rebate lowers it toward zero, and decay scales it down on each step. The
  law fires when s exceeds theta and is imminent when one more support would cross it. adapt
  lowers theta toward theta_min after a clean outcome and raises it toward theta_max after a
  reopened one.
  - new/1 builds a law from a map, using theta or theta_init as the threshold
  - support/1, rebate/1, decay/1, reset/1 change the stimulus level
  - fires?/1 and imminent?/1 report threshold status
  - adapt/2 applies a :clean or :reopened outcome to theta
  """

  @defaults %{
    theta_min: 4.0,
    theta_max: 100.0,
    theta_init: 12.0,
    delta: 4.0,
    xi: 2.0,
    phi_reopen: 5.0,
    zeta: 0.98
  }

  @type t :: %{s: float(), theta: float(), params: map()}

  def defaults, do: @defaults

  @spec new(map()) :: t()
  def new(params \\ %{}) do
    {theta, params} = Map.pop(params, :theta)
    merged = Map.merge(@defaults, params)
    %{s: 0.0, theta: theta || merged.theta_init, params: merged}
  end

  @spec support(t()) :: t()
  def support(law), do: %{law | s: law.s + law.params.delta}

  @spec decay(t()) :: t()
  def decay(law), do: %{law | s: law.s * law.params.zeta}

  @spec rebate(t()) :: t()
  def rebate(law), do: %{law | s: max(0.0, law.s - law.params.delta)}

  @spec fires?(t()) :: boolean()
  def fires?(law), do: law.s > law.theta

  @spec imminent?(t()) :: boolean()
  def imminent?(law), do: not fires?(law) and law.s + law.params.delta > law.theta

  @spec reset(t()) :: t()
  def reset(law), do: %{law | s: 0.0}

  @spec adapt(t(), :clean | :reopened) :: t()
  def adapt(law, :clean), do: %{law | theta: max(law.params.theta_min, law.theta - law.params.xi)}

  def adapt(law, :reopened),
    do: %{law | theta: min(law.params.theta_max, law.theta + law.params.phi_reopen)}
end
