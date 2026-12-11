# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.PowersEvolutionTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Auditor.Powers

  @w {:test, "powers-evolution"}

  setup do
    priors =
      for k <- [:evolution_mode, :evolution_mode_boot],
          into: %{},
          do: {k, Application.fetch_env(:crane, k)}

    on_exit(fn ->
      for {k, prior} <- priors do
        case prior do
          {:ok, v} -> Application.put_env(:crane, k, v)
          :error -> Application.delete_env(:crane, k)
        end
      end
    end)

    :ok
  end

  defp boot(mode) do
    Application.put_env(:crane, :evolution_mode, mode)
    Application.put_env(:crane, :evolution_mode_boot, mode)
  end

  defp lever(target, basis \\ :majority),
    do:
      Powers.exercise(@w, :set_guard_mode, %{target: target},
        basis: basis,
        emitter: fn _, _, _ -> :ok end
      )

  test "evolution:observe stops the doors; evolution:enforce restores the boot mode" do
    boot(:enact)
    assert Crane.Evolution.enacting?()

    assert {:ok, {Crane.Evolution, :observe, :observe}} = lever("evolution:observe")
    assert Crane.Evolution.mode() == :observe
    refute Crane.Evolution.enacting?()
    assert Crane.Evolution.door_mode("script") == :observe

    assert {:ok, {Crane.Evolution, :enforce, :enact}} = lever("evolution:enforce", :unanimous)
    assert Crane.Evolution.mode() == :enact
  end

  test "the separate guard/mode args reach it too" do
    boot(:enact)

    assert {:ok, {Crane.Evolution, :observe, :observe}} =
             Powers.exercise(@w, :set_guard_mode, %{guard: "evolution", mode: "observe"},
               basis: :majority,
               emitter: fn _, _, _ -> :ok end
             )

    assert Crane.Evolution.mode() == :observe
  end

  test "booted at :observe, enforce does NOT reach :enact" do
    boot(:observe)
    assert {:ok, {Crane.Evolution, :enforce, :observe}} = lever("evolution:enforce")
    assert Crane.Evolution.mode() == :observe
    refute Crane.Evolution.enacting?()
  end

  test "booted :off, neither observe nor enforce arms anything" do
    boot(:off)
    assert {:ok, {Crane.Evolution, :observe, :off}} = lever("evolution:observe")
    assert {:ok, {Crane.Evolution, :enforce, :off}} = lever("evolution:enforce")
    assert Crane.Evolution.mode() == :off
  end

  test "a non-committee basis is refused, and the mode is untouched" do
    boot(:enact)

    assert {:error, {:committee_basis_required, :set_guard_mode, :unilateral}} =
             lever("evolution:observe", :unilateral)

    assert {:error, {:committee_basis_required, :set_guard_mode, :escalated}} =
             lever("evolution:observe", :escalated)

    assert Crane.Evolution.mode() == :enact
  end

  test "no warrant, no act" do
    boot(:enact)

    assert {:error, :not_an_auditor} =
             Powers.exercise(
               "orchestrator:watch",
               :set_guard_mode,
               %{target: "evolution:observe"},
               basis: :majority
             )

    assert Crane.Evolution.mode() == :enact
  end

  test "only observe and enforce are modes the lever takes" do
    boot(:enact)
    assert {:error, {:bad_guard_or_mode, "evolution", "enact"}} = lever("evolution:enact")
    assert {:error, {:bad_guard_or_mode, "evolution", "off"}} = lever("evolution:off")
    assert Crane.Evolution.mode() == :enact
  end

  test "the existing guards are unchanged (CONTROL)" do
    prior = Crane.Governance.OverrideGuard.status().mode
    on_exit(fn -> Crane.Governance.OverrideGuard.set_mode(prior) end)

    assert {:ok, {Crane.Governance.OverrideGuard, :observe, :ok}} =
             lever("override_guard:observe")
  end
end
