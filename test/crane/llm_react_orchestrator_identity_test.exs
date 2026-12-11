# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.LlmReactOrchestratorIdentityTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Jobs.LlmReact
  alias Crane.Orchestrator.{Plan, SubGoal}

  describe "orchestrator identity normalization" do
    test "string keys are picked up, exactly like channel" do
      payload =
        LlmReact.normalize_payload(%{
          "goal" => "do the thing",
          "channel" => "telegram",
          "orchestrator_initiative" => "init-7",
          "orchestrator_sub_goal" => "sg-3"
        })

      assert payload.channel == "telegram"
      assert payload.orchestrator_initiative == "init-7"
      assert payload.orchestrator_sub_goal == "sg-3"
    end

    test "atom keys are picked up too (the across-steps carry path)" do
      payload =
        LlmReact.normalize_payload(%{
          goal: "do the thing",
          orchestrator_initiative: "init-7",
          orchestrator_sub_goal: "sg-3"
        })

      assert payload.orchestrator_initiative == "init-7"
      assert payload.orchestrator_sub_goal == "sg-3"
    end

    test "survives a normalize → carry-forward → normalize round trip" do
      first =
        LlmReact.normalize_payload(%{
          "goal" => "do the thing",
          "orchestrator_initiative" => "init-7",
          "orchestrator_sub_goal" => "sg-3"
        })

      second = LlmReact.normalize_payload(%{first | step: 2})

      assert second.orchestrator_initiative == "init-7"
      assert second.orchestrator_sub_goal == "sg-3"
    end

    test "nil for non-orchestrator jobs (chat units, direct submissions)" do
      payload = LlmReact.normalize_payload(%{"goal" => "hello", "channel" => "telegram"})

      assert payload.orchestrator_initiative == nil
      assert payload.orchestrator_sub_goal == nil
    end

    test "an actual Engine dispatch payload normalizes to its own plan node" do
      sg = SubGoal.new("sg-3", "Analyze findings")
      {:ok, plan} = Plan.add_sub_goal(Plan.new("plan-1", "init-7"), sg)
      {:ok, _plan} = Plan.activate(plan)

      dispatch_payload = %{
        "goal" => sg.goal,
        "max_steps" => 10,
        "orchestrator_initiative" => "init-7",
        "orchestrator_sub_goal" => sg.id
      }

      payload = LlmReact.normalize_payload(dispatch_payload)

      assert payload.orchestrator_initiative == "init-7"
      assert payload.orchestrator_sub_goal == "sg-3"
    end
  end
end
