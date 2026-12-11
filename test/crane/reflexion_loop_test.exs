# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ReflexionLoopTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Tools.ReflexionLoop

  setup do
    old_delegate = Application.get_env(:crane, :reflexion_loop_delegate_fn)
    old_evaluate = Application.get_env(:crane, :reflexion_loop_evaluate_fn)
    old_event_log = Application.get_env(:crane, :reflexion_loop_event_log_fn)
    old_bridge = Application.get_env(:crane, :reflexion_loop_trajectory_bridge_fn)

    on_exit(fn ->
      restore_env(:reflexion_loop_delegate_fn, old_delegate)
      restore_env(:reflexion_loop_evaluate_fn, old_evaluate)
      restore_env(:reflexion_loop_event_log_fn, old_event_log)
      restore_env(:reflexion_loop_trajectory_bridge_fn, old_bridge)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:crane, key)
  defp restore_env(key, val), do: Application.put_env(:crane, key, val)

  defp stub_delegate(fun), do: Application.put_env(:crane, :reflexion_loop_delegate_fn, fun)
  defp stub_evaluate(fun), do: Application.put_env(:crane, :reflexion_loop_evaluate_fn, fun)

  defp capture_bridge_calls do
    test_pid = self()

    Application.put_env(:crane, :reflexion_loop_trajectory_bridge_fn, fn job_id, lesson ->
      send(test_pid, {:bridge_call, job_id, lesson})
      {:ok, %{source_job: job_id}}
    end)
  end

  defp collect_bridge_calls do
    Stream.repeatedly(fn ->
      receive do
        {:bridge_call, job_id, lesson} -> {job_id, lesson}
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
  end

  defp capture_lessons do
    test_pid = self()

    Application.put_env(:crane, :reflexion_loop_event_log_fn, fn stream, type, payload ->
      send(test_pid, {:lesson, stream, type, payload})
      :ok
    end)
  end

  defp collect_lessons do
    Stream.repeatedly(fn ->
      receive do
        {:lesson, stream, type, payload} -> {stream, type, payload}
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
  end

  test "missing goal is a schema error" do
    assert {:error, :schema, _} =
             ReflexionLoop.execute(%{"__job_id__" => "j1", "eval_domain" => "code-review"})
  end

  test "missing eval_domain is a schema error" do
    assert {:error, :schema, _} =
             ReflexionLoop.execute(%{"__job_id__" => "j1", "goal" => "do the thing"})
  end

  test "blank goal/eval_domain is a schema error" do
    assert {:error, :schema, _} =
             ReflexionLoop.execute(%{"__job_id__" => "j1", "goal" => "  ", "eval_domain" => "x"})
  end

  test "missing __job_id__ is a schema error" do
    assert {:error, :schema, msg} =
             ReflexionLoop.execute(%{"goal" => "do the thing", "eval_domain" => "code-review"})

    assert msg =~ "__job_id__"
  end

  test "score above threshold on the first attempt succeeds without retrying" do
    capture_lessons()

    stub_delegate(fn params ->
      assert params["goal"] == "write a haiku"
      {:ok, %{sub_job_id: "sub-1", result: "an artifact", completed: true}}
    end)

    stub_evaluate(fn params ->
      assert params["artifact"] == "an artifact"
      assert params["domain"] == "poetry"

      {:ok,
       %{
         evaluator_id: "critic",
         routed_via: :directory,
         domain: "poetry",
         score: 0.9,
         assessment: "solid",
         suggestions: "",
         credibility: 0.5
       }}
    end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-1",
               "goal" => "write a haiku",
               "eval_domain" => "poetry"
             })

    assert result.score == 0.9
    assert result.artifact == "an artifact"
    assert result.attempts == 1
    assert result.exhausted == false

    lessons = collect_lessons()
    assert [{"job:job-1", "reflexion_lesson", payload}] = lessons
    assert payload.attempt_number == 1
    assert payload.score == 0.9
    assert payload.outcome == :success
    assert payload.eval_domain == "poetry"
    assert payload.assessment == "solid"
  end

  test "a low-scoring attempt retries with folded-in feedback, then succeeds" do
    capture_lessons()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    stub_delegate(fn params ->
      n = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)

      if n == 1 do
        refute params["goal"] =~ "Previous attempt scored"
      else
        assert params["goal"] =~ "Previous attempt scored 0.3"
        assert params["goal"] =~ "needs more detail"
      end

      {:ok, %{sub_job_id: "sub-#{n}", result: "artifact v#{n}", completed: true}}
    end)

    stub_evaluate(fn params ->
      if params["artifact"] == "artifact v1" do
        {:ok,
         %{
           evaluator_id: "critic",
           routed_via: :directory,
           domain: "code-review",
           score: 0.3,
           assessment: "too shallow",
           suggestions: "needs more detail",
           credibility: 0.5
         }}
      else
        {:ok,
         %{
           evaluator_id: "critic",
           routed_via: :directory,
           domain: "code-review",
           score: 0.85,
           assessment: "much better",
           suggestions: "",
           credibility: 0.5
         }}
      end
    end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-2",
               "goal" => "review this diff",
               "eval_domain" => "code-review",
               "max_attempts" => 3
             })

    assert result.score == 0.85
    assert result.artifact == "artifact v2"
    assert result.attempts == 2
    assert result.exhausted == false

    lessons = collect_lessons()

    assert [
             {"job:job-2", "reflexion_lesson",
              %{attempt_number: 1, outcome: :retrying, score: 0.3}},
             {"job:job-2", "reflexion_lesson",
              %{attempt_number: 2, outcome: :success, score: 0.85}}
           ] = lessons
  end

  test "exhausts max_attempts when every attempt stays below threshold, returns the best attempt" do
    capture_lessons()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    stub_delegate(fn _params ->
      n = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)
      {:ok, %{sub_job_id: "sub-#{n}", result: "attempt #{n}", completed: true}}
    end)

    stub_evaluate(fn params ->
      score = if params["artifact"] == "attempt 2", do: 0.5, else: 0.2

      {:ok,
       %{
         evaluator_id: "critic",
         routed_via: :directory,
         domain: "prose",
         score: score,
         assessment: "not there yet",
         suggestions: "tighten it up",
         credibility: 0.5
       }}
    end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-3",
               "goal" => "write prose",
               "eval_domain" => "prose",
               "max_attempts" => 3,
               "score_threshold" => 0.7
             })

    assert result.score == 0.5
    assert result.artifact == "attempt 2"
    assert result.attempts == 3
    assert result.exhausted == true

    lessons = collect_lessons()
    assert length(lessons) == 3
    assert {_, _, %{attempt_number: 3, outcome: :exhausted}} = List.last(lessons)
  end

  test "a delegate failure is treated as an unscored attempt and can still exhaust" do
    capture_lessons()

    stub_delegate(fn _params -> {:error, :not_found, "no such actor"} end)
    stub_evaluate(fn _params -> flunk("evaluate should not be called when delegate fails") end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-4",
               "goal" => "do it",
               "eval_domain" => "x",
               "max_attempts" => 1
             })

    assert result.exhausted == true
    assert result.score == nil
    assert result.artifact == nil

    assert [{"job:job-4", "reflexion_lesson", payload}] = collect_lessons()
    assert payload.outcome == :exhausted
    assert payload.score == nil
    assert payload.assessment =~ "delegation failed"
  end

  test "an evaluate failure is treated as an unscored attempt and can still exhaust" do
    capture_lessons()

    stub_delegate(fn _params -> {:ok, %{sub_job_id: "s", result: "artifact", completed: true}} end)

    stub_evaluate(fn _params -> {:error, :not_found, "no evaluator"} end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-5",
               "goal" => "do it",
               "eval_domain" => "x",
               "max_attempts" => 1
             })

    assert result.exhausted == true
    assert result.score == nil

    assert [{"job:job-5", "reflexion_lesson", payload}] = collect_lessons()
    assert payload.assessment =~ "evaluation failed"
  end

  test "the trajectory bridge is called with the exhausted lesson, keyed on job_id" do
    capture_lessons()
    capture_bridge_calls()

    stub_delegate(fn _params -> {:ok, %{sub_job_id: "s", result: "attempt", completed: true}} end)

    stub_evaluate(fn _params ->
      {:ok,
       %{
         evaluator_id: "critic",
         routed_via: :directory,
         domain: "prose",
         score: 0.1,
         assessment: "way off",
         suggestions: "start over",
         credibility: 0.5
       }}
    end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-bridge-1",
               "goal" => "write prose",
               "eval_domain" => "prose",
               "max_attempts" => 1
             })

    assert result.exhausted == true

    assert [{"job-bridge-1", lesson}] = collect_bridge_calls()
    assert lesson.outcome == :exhausted
    assert lesson.score == 0.1
    assert lesson.assessment == "way off"
    assert lesson.goal == "write prose"
  end

  test "the trajectory bridge is NOT called for :success or :retrying outcomes" do
    capture_lessons()
    capture_bridge_calls()
    {:ok, counter} = Agent.start_link(fn -> 0 end)

    stub_delegate(fn _params ->
      n = Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end)
      {:ok, %{sub_job_id: "s-#{n}", result: "attempt v#{n}", completed: true}}
    end)

    stub_evaluate(fn params ->
      if params["artifact"] == "attempt v1" do
        {:ok,
         %{
           evaluator_id: "critic",
           routed_via: :directory,
           domain: "code-review",
           score: 0.3,
           assessment: "too shallow",
           suggestions: "more detail",
           credibility: 0.5
         }}
      else
        {:ok,
         %{
           evaluator_id: "critic",
           routed_via: :directory,
           domain: "code-review",
           score: 0.9,
           assessment: "great",
           suggestions: "",
           credibility: 0.5
         }}
      end
    end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-bridge-2",
               "goal" => "review this diff",
               "eval_domain" => "code-review",
               "max_attempts" => 3
             })

    assert result.exhausted == false
    assert collect_bridge_calls() == []
  end

  test "a trajectory bridge failure does not change the loop's own {:ok, result} contract" do
    capture_lessons()

    Application.put_env(:crane, :reflexion_loop_trajectory_bridge_fn, fn _job_id, _lesson ->
      {:error, :disk_full}
    end)

    stub_delegate(fn _params -> {:error, :not_found, "no such actor"} end)
    stub_evaluate(fn _params -> flunk("evaluate should not be called when delegate fails") end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-bridge-3",
               "goal" => "do it",
               "eval_domain" => "x",
               "max_attempts" => 1
             })

    assert result.exhausted == true
  end

  test "a successful result is stamped with a verified_at ISO8601 timestamp" do
    capture_lessons()

    stub_delegate(fn _params -> {:ok, %{sub_job_id: "s", result: "artifact", completed: true}} end)

    stub_evaluate(fn _params ->
      {:ok,
       %{
         evaluator_id: "critic",
         routed_via: :directory,
         domain: "poetry",
         score: 0.9,
         assessment: "solid",
         suggestions: "",
         credibility: 0.5
       }}
    end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-fresh-1",
               "goal" => "write a haiku",
               "eval_domain" => "poetry"
             })

    assert {:ok, _, _} = DateTime.from_iso8601(result.verified_at)
  end

  test "an exhausted result is also stamped with a verified_at ISO8601 timestamp" do
    capture_lessons()

    stub_delegate(fn _params -> {:error, :not_found, "no such actor"} end)
    stub_evaluate(fn _params -> flunk("evaluate should not be called when delegate fails") end)

    assert {:ok, result} =
             ReflexionLoop.execute(%{
               "__job_id__" => "job-fresh-2",
               "goal" => "do it",
               "eval_domain" => "x",
               "max_attempts" => 1
             })

    assert result.exhausted == true
    assert {:ok, _, _} = DateTime.from_iso8601(result.verified_at)
  end

  test "reflexion-loop is registered as a builtin tool-actor" do
    assert {:direct, "reflexion-loop", Crane.Tools.ReflexionLoop} =
             Crane.ExpertiseDirectoryServer.dispatch("reflexion-loop")

    assert Crane.Tools.ReflexionLoop =
             Crane.ExpertiseDirectoryServer.resolve_tool_module("reflexion_loop")

    assert "reflexion_loop" in Crane.ExpertiseDirectoryServer.list_tools()
  end
end
