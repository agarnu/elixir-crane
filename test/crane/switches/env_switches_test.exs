# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Switches.EnvSwitchesTest do
  use ExUnit.Case, async: false

  @runtime Path.expand("../../../config/runtime.exs", __DIR__)

  @vars ~w(
    CRANE_CURIOSITY_MODE CRANE_AUDITOR_SCHEDULE CRANE_ORCHESTRATOR_WATCH_MODE
    CRANE_SANDBOX_REQUIRE_FENCE CRANE_MEMORY_LESSONS CRANE_EVOLUTION_MODE
    CRANE_TRACE_ACTIVATION_KINDS CRANE_TRACE_TRIAGE_ANIMATION CRANE_TRACE_ENACT_SEARCH_TIERS
    CRANE_GAP_NOTICE_MODE CRANE_AUDIT_FOLLOWUP_MODE CRANE_SPAWN_TRIAGE_MODE
    CRANE_DENIAL_RECURRENCE CRANE_CODE_JUDGE_MODE CRANE_REQUEST_HISTORY_MODE
    CRANE_ASKED_BEFORE_MODE CRANE_WAKE_MODE CRANE_CURIOSITY_WINDOW_SLOTS
    CRANE_TRACE_ENACT_CHANNELS CRANE_TRACE_CLOSER_VIEW_CHANNELS CRANE_ENGINEER_ENABLED
  )

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})
    Enum.each(@vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    :ok
  end

  defp prod(env \\ %{}) do
    Enum.each(env, fn {k, v} -> System.put_env(k, v) end)
    @runtime |> Config.Reader.read!(env: :prod, target: :host) |> Keyword.fetch!(:crane)
  end

  defp prod_error(var, value) do
    System.put_env(var, value)
    error = assert_raise ArgumentError, fn -> Config.Reader.read!(@runtime, env: :prod) end
    assert error.message =~ "#{var} must be"
    assert error.message =~ inspect(value)
  end

  describe "CRANE_CURIOSITY_MODE" do
    test "sets the loop mode and the event-trigger mode together" do
      for {value, mode} <- [{"active", :active}, {"observe", :observe}, {"off", :off}] do
        crane = prod(%{"CRANE_CURIOSITY_MODE" => value})
        assert crane[:curiosity_loop_mode] == mode
        assert crane[:curiosity_event_trigger_mode] == mode
      end
    end

    test "defaults to observe and refuses an unknown value" do
      assert prod()[:curiosity_loop_mode] == :observe
      prod_error("CRANE_CURIOSITY_MODE", "enact")
    end
  end

  describe "CRANE_AUDITOR_SCHEDULE" do
    test "on / off, default on, unknown refused" do
      assert prod()[:auditor_scheduler] == true
      assert prod(%{"CRANE_AUDITOR_SCHEDULE" => "off"})[:auditor_scheduler] == false
      assert prod(%{"CRANE_AUDITOR_SCHEDULE" => "on"})[:auditor_scheduler] == true
      prod_error("CRANE_AUDITOR_SCHEDULE", "sometimes")
    end
  end

  describe "CRANE_ORCHESTRATOR_WATCH_MODE" do
    test "off / observe, default off, unknown refused" do
      assert prod()[:orchestrator_watch_mode] == :off

      assert prod(%{"CRANE_ORCHESTRATOR_WATCH_MODE" => "observe"})[:orchestrator_watch_mode] ==
               :observe

      prod_error("CRANE_ORCHESTRATOR_WATCH_MODE", "enact")
    end
  end

  describe "CRANE_SANDBOX_REQUIRE_FENCE" do
    test "true / false, default true, unknown refused" do
      assert prod()[:sandbox_require_fence] == true
      assert prod(%{"CRANE_SANDBOX_REQUIRE_FENCE" => "false"})[:sandbox_require_fence] == false
      prod_error("CRANE_SANDBOX_REQUIRE_FENCE", "no")
    end
  end

  describe "CRANE_MEMORY_LESSONS" do
    test "on / off, default on, unknown refused" do
      assert prod()[:memory_lessons] == true
      assert prod(%{"CRANE_MEMORY_LESSONS" => "off"})[:memory_lessons] == false
      prod_error("CRANE_MEMORY_LESSONS", "false")
    end
  end

  test "with no environment at all the node starts in its most conservative posture" do
    crane = prod()

    assert crane[:evolution_mode] == :observe
    assert crane[:trace_activation_kinds] == []
    assert crane[:trace_triage_animation] == :observe
    assert crane[:trace_enact_search_tiers] == false
    assert crane[:gap_notice_mode] == :observe
    assert crane[:audit_followup_mode] == :observe
    assert crane[:spawn_triage_mode] == :observe
    assert crane[:denial_recurrence_mode] == :observe
    assert crane[:code_judge_mode] == :off
    assert crane[:request_history_mode] == :off
    assert crane[:asked_before_mode] == :observe
    assert crane[:wake_mode] == :enact
    assert crane[:curiosity_window_slots_utc] == [{0, 0}, {12, 0}]
    assert crane[:trace_enact_channels] == []
    assert crane[:trace_closer_view_channels] == ["operator", "telegram_operator"]
  end

  test "the engineer channel becomes a trace perceiver only when it is enabled" do
    crane = prod(%{"CRANE_ENGINEER_ENABLED" => "true"})
    assert crane[:trace_enact_channels] == ["engineer"]
    assert crane[:trace_closer_view_channels] == ["engineer", "operator", "telegram_operator"]
  end

  test "under the test environment the new switches set nothing" do
    System.put_env("CRANE_CURIOSITY_MODE", "off")
    crane = @runtime |> Config.Reader.read!(env: :test, target: :host) |> Keyword.get(:crane, [])

    for key <- [:orchestrator_watch_mode, :sandbox_require_fence, :memory_lessons] do
      refute Keyword.has_key?(crane, key), "#{key} was set under :test"
    end

    refute Keyword.has_key?(crane, :curiosity_loop_mode)
  end
end
