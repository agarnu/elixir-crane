# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.StepBudgetTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.StepBudget
  defp job_id(ctx), do: "test-#{ctx.test}-#{System.unique_integer([:positive])}"

  test "register returns :ok and re-register is rejected", ctx do
    id = job_id(ctx)
    assert :ok = StepBudget.register(id, 5)
    assert {:error, :already_registered} = StepBudget.register(id, 5)
    StepBudget.done(id)
  end

  test "increment counts up and status reflects usage", ctx do
    id = job_id(ctx)
    :ok = StepBudget.register(id, 10)

    assert :ok = StepBudget.increment(id)
    assert :ok = StepBudget.increment(id)
    assert %{used: 2, max: 10} = StepBudget.status(id)

    StepBudget.done(id)
  end

  test "budget exhaustion returns {:halt, :budget_exceeded} at max", ctx do
    id = job_id(ctx)
    :ok = StepBudget.register(id, 3)

    assert :ok = StepBudget.increment(id)
    assert :ok = StepBudget.increment(id)
    assert {:halt, :budget_exceeded} = StepBudget.increment(id)
    assert %{used: 3, max: 3, halted: true} = StepBudget.status(id)

    StepBudget.done(id)
  end

  test "max_steps of 1 halts on the first increment", ctx do
    id = job_id(ctx)
    :ok = StepBudget.register(id, 1)
    assert {:halt, :budget_exceeded} = StepBudget.increment(id)
    StepBudget.done(id)
  end

  test "increment/status on unregistered job returns {:error, :not_registered}", ctx do
    id = job_id(ctx)
    assert {:error, :not_registered} = StepBudget.increment(id)
    assert {:error, :not_registered} = StepBudget.status(id)
  end

  test "done/1 deregisters the job", ctx do
    id = job_id(ctx)
    :ok = StepBudget.register(id, 5)
    :ok = StepBudget.increment(id)

    StepBudget.done(id)
    _ = StepBudget.all()
    assert {:error, :not_registered} = StepBudget.status(id)
    assert :ok = StepBudget.register(id, 5)
    StepBudget.done(id)
  end

  test "all/0 includes registered jobs", ctx do
    id = job_id(ctx)
    :ok = StepBudget.register(id, 7)
    assert %{^id => %{used: 0, max: 7}} = StepBudget.all()
    StepBudget.done(id)
  end
end
