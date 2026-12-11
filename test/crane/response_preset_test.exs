# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ResponsePresetTest do
  use ExUnit.Case, async: true

  alias Crane.ResponsePreset

  test "small budgets (<= wrap_up_at) keep the old exact max_steps - 1 trigger" do
    refute ResponsePreset.predict(%{step: 4, max_steps: 6, prev_outcome: :success}).pattern ==
             :done

    assert ResponsePreset.predict(%{step: 5, max_steps: 6, prev_outcome: :success}).pattern ==
             :done
  end

  test "large budgets fire the :done nudge at the fixed wrap-up point, not one step before the ceiling" do
    refute ResponsePreset.predict(%{step: 21, max_steps: 35, prev_outcome: :success}).pattern ==
             :done

    assert ResponsePreset.predict(%{step: 22, max_steps: 35, prev_outcome: :success}).pattern ==
             :done

    assert ResponsePreset.predict(%{step: 34, max_steps: 35, prev_outcome: :success}).pattern ==
             :done
  end

  test "other patterns are unaffected by the wrap-up decoupling" do
    assert ResponsePreset.predict(%{step: 1, max_steps: 35, prev_outcome: nil}).pattern ==
             :first_step

    assert ResponsePreset.predict(%{step: 5, max_steps: 35, prev_outcome: :malformed}).pattern ==
             :recovery

    assert ResponsePreset.predict(%{step: 5, max_steps: 35, prev_outcome: :failure}).pattern ==
             :recovery

    assert ResponsePreset.predict(%{step: 5, max_steps: 35, prev_outcome: :success}).pattern ==
             :tool_call
  end
end
