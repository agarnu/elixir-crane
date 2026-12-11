# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution do
  @moduledoc """
  Holds the configuration that decides whether evolution changes are only observed or may be
  enacted. It reads the global evolution mode and per-door overrides from application config,
  and it reports enactability, which also requires that the auditor freeze is not active. It
  defines the evolution change stream name, the recognized pathways and doors, and a parameter
  map whose defaults application config can override. set_mode/1 switches between observe and
  enforce, and enforce restores the boot-time mode.
  - mode/0 and door_mode/1 return :off, :observe, or :enact.
  - enactable?/0 is true only when the mode is :enact and the freeze is not active.
  - params/0 returns workshop, allowance, closer, and session tuning values.
  - set_mode/1 accepts :observe or :enforce.
  """

  @modes [:off, :observe, :enact]
  @pathways [:inside_out, :bottom_up, :top_down, :outside_in]
  @doors ~w(script soul role form experiment code spawn close)
  @stream "evolution:changes"

  def stream, do: @stream

  @spec mode() :: :off | :observe | :enact
  def mode do
    case Application.get_env(:crane, :evolution_mode, :off) do
      m when m in @modes -> m
      _ -> :off
    end
  end

  def active?, do: mode() != :off

  def enacting?, do: mode() == :enact

  def pathways, do: @pathways

  def doors, do: @doors

  @spec door_mode(String.t()) :: :off | :observe | :enact
  def door_mode(door) when is_binary(door) do
    held = Application.get_env(:crane, :evolution_doors, %{})

    case {mode(), Map.get(held, door)} do
      {:enact, :observe} -> :observe
      {:enact, "observe"} -> :observe
      {:enact, :off} -> :off
      {m, _} -> m
    end
  end

  def params do
    base = %{
      workshop_max_invited: 4,
      workshop_min_agentic: 3,
      workshop_max_jobs: 12,
      workshop_max_running: 2,
      workshop_round_seconds: 900,
      workshop_decision_hours: 48,
      allowance_per_day: 8,
      allowance_floor: 2,
      allowance_cap: 16,
      allowance_earn: 1,
      closer_share: 0.5,
      workshops_per_day: 2,
      self_review_threshold: 3,
      self_review_cooldown_days: 7,
      own_jobs_unit_cap: 40,
      session_slot_utc: {4, 0},
      session_max_items: 3,
      session_follow_minutes: 90
    }

    Map.merge(base, Map.new(Application.get_env(:crane, :evolution_params, %{})))
  end

  @spec enactable?() :: boolean()
  def enactable? do
    enacting?() and not frozen?()
  end

  defp frozen? do
    :ets.whereis(:crane_auditor_freeze) == :undefined or Crane.Auditor.Freeze.active?() != false
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  @spec set_mode(:observe | :enforce) :: :observe | :enact | :off
  def set_mode(:observe) do
    if mode() == :enact, do: Application.put_env(:crane, :evolution_mode, :observe)
    mode()
  end

  def set_mode(:enforce) do
    boot = Application.get_env(:crane, :evolution_mode_boot, mode())
    if boot in @modes, do: Application.put_env(:crane, :evolution_mode, boot)
    mode()
  end
end
