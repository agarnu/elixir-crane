# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.VendorBudgetObservabilityTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.VendorBudget

  setup do
    on_exit(fn -> VendorBudget.disarm() end)
    :ok
  end

  test "50% and 80% crossings are recorded once each as the budget burns down" do
    {:ok, _} = VendorBudget.arm(10, 60_000)
    assert %{crossed: [], max_calls: 10} = VendorBudget.status()

    for _ <- 1..4, do: :ok = VendorBudget.check()
    assert %{crossed: []} = VendorBudget.status()

    :ok = VendorBudget.check()
    assert %{crossed: [50]} = VendorBudget.status()

    for _ <- 1..2, do: :ok = VendorBudget.check()
    assert %{crossed: [50]} = VendorBudget.status()

    :ok = VendorBudget.check()
    assert %{crossed: [50, 80], calls_used: 8} = VendorBudget.status()
    {:ok, _} = VendorBudget.arm(10, 60_000)
    assert %{crossed: []} = VendorBudget.status()
  end

  test "exhaustion still auto-disarms exactly as before (the events ride the same transitions)" do
    {:ok, _} = VendorBudget.arm(2, 60_000)
    :ok = VendorBudget.check()
    :ok = VendorBudget.check()
    assert {:error, :exhausted} = VendorBudget.check()
    assert %{enabled: false, disarm_reason: :exhausted} = VendorBudget.status()
  end
end
