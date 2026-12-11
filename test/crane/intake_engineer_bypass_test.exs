# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Channels.IntakeEngineerBypassTest do
  use ExUnit.Case, async: false

  alias Crane.Channels.Intake

  describe "conversational?/1" do
    test "catches plain knowledge/chat questions" do
      assert Intake.conversational?("What is your step budget?")
      assert Intake.conversational?("How does reflexion influence your decisions?")
      assert Intake.conversational?("Thanks, that clarifies things.")
      assert Intake.conversational?("Which failure modes worry you most?")
    end

    test "rejects messages with actionable verbs" do
      refute Intake.conversational?("Count the in_progress items")

      refute Intake.conversational?(
               "Pick the most actionable initiative and take one concrete step"
             )

      refute Intake.conversational?("please delegate this to another actor")
    end

    test "rejects messages containing filesystem paths" do
      refute Intake.conversational?("what is in /data/blackboard.json right now?")
      refute Intake.conversational?("summarize ~/notes/todo.md for me")
    end

    test "rejects code fences, initiative context blocks, and long text" do
      refute Intake.conversational?("what does this mean? ```elixir\n:ok\n```")
      refute Intake.conversational?("[Initiative context — init-1]\nGoal: x\nSender message: hi")
      refute Intake.conversational?(String.duplicate("word ", 400))
    end

    test "documented miss: question phrased with an action verb falls through" do
      refute Intake.conversational?(
               "Is there a mechanism to abort a backend job when the caller times out?"
             )
    end
  end

  @conversational_text "What is your view on failure modes?"

  defp engineer_payload(text) do
    %{
      channel: "engineer",
      sender_id: "engineer",
      actor_id: "engineer",
      text: text,
      attachments: [],
      attribution: %{role: :human_interface, channel: "engineer"}
    }
  end

  defp with_bypass_enabled(fun) do
    prev = Application.get_env(:crane, :engineer_react_bypass)
    Application.put_env(:crane, :engineer_react_bypass, true)

    try do
      fun.()
    after
      if prev != nil,
        do: Application.put_env(:crane, :engineer_react_bypass, prev),
        else: Application.delete_env(:crane, :engineer_react_bypass)
    end
  end

  defp capture_enqueue(me) do
    fn _goal, jp ->
      send(me, {:enqueued, jp})
      {:ok, "job-bypass-test"}
    end
  end

  test "bypass is OFF by default: conversational engineer text still enqueues a job" do
    me = self()

    assert {:ok, ["react reply"]} =
             Intake.process(engineer_payload(@conversational_text),
               enqueue_fn: capture_enqueue(me),
               wait_fn: fn _ -> "react reply" end,
               complete_fn: fn _ ->
                 flunk("complete_fn must not be called when bypass is disabled")
               end
             )

    assert_received {:enqueued, _}
  end

  test "bypass enabled: conversational engineer text answers directly, no job" do
    me = self()

    with_bypass_enabled(fn ->
      assert {:ok, ["direct answer"]} =
               Intake.process(engineer_payload(@conversational_text),
                 enqueue_fn: capture_enqueue(me),
                 wait_fn: fn _ -> flunk("wait_fn must not be called on the bypass path") end,
                 complete_fn: fn text ->
                   send(me, {:completed, text})
                   {:ok, "direct answer"}
                 end
               )

      assert_received {:completed, @conversational_text}
      refute_received {:enqueued, _}
    end)
  end

  test "bypass enabled: actionable text falls through to the ReAct path" do
    me = self()

    with_bypass_enabled(fn ->
      assert {:ok, ["react reply"]} =
               Intake.process(engineer_payload("count the in_progress initiatives"),
                 enqueue_fn: capture_enqueue(me),
                 wait_fn: fn _ -> "react reply" end,
                 complete_fn: fn _ -> flunk("actionable text must not bypass") end
               )

      assert_received {:enqueued, jp}
      assert jp["channel"] == "engineer"
      assert jp["dialogue"] == true
    end)
  end

  test "bypass enabled: non-engineer channels are unaffected" do
    me = self()

    with_bypass_enabled(fn ->
      payload = %{
        channel: "telegram",
        sender_id: "111",
        actor_id: "concierge",
        text: @conversational_text,
        attachments: []
      }

      assert {:ok, ["react reply"]} =
               Intake.process(payload,
                 enqueue_fn: capture_enqueue(me),
                 wait_fn: fn _ -> "react reply" end,
                 complete_fn: fn _ -> flunk("bypass is scoped to the engineer channel") end
               )

      assert_received {:enqueued, _}
    end)
  end

  test "bypass enabled: truncated completion is delivered with disclaimer, no fallthrough, no retry" do
    me = self()
    partial = "<think>\nOscillating deliberation that hit the token cap mid-flow"

    with_bypass_enabled(fn ->
      assert {:ok, [reply]} =
               Intake.process(engineer_payload(@conversational_text),
                 enqueue_fn: capture_enqueue(me),
                 wait_fn: fn _ -> flunk("truncated bypass must not fall back to ReAct") end,
                 complete_fn: fn _ -> {:truncated, partial} end
               )

      assert String.starts_with?(reply, partial)
      assert reply =~ "cut off before completion"
      refute_received {:enqueued, _}
    end)
  end

  test "bypass enabled: completion error falls through to the ReAct path" do
    me = self()

    with_bypass_enabled(fn ->
      assert {:ok, ["react reply"]} =
               Intake.process(engineer_payload(@conversational_text),
                 enqueue_fn: capture_enqueue(me),
                 wait_fn: fn _ -> "react reply" end,
                 complete_fn: fn _ -> {:error, :backend_down} end
               )

      assert_received {:enqueued, jp}
      assert jp["channel"] == "engineer"
      assert jp["dialogue"] == true
      assert jp["attribution"] == %{role: :human_interface, channel: "engineer"}
    end)
  end
end
