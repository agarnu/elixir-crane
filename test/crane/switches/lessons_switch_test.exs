# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Switches.LessonsSwitchTest do
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.Jobs.LlmReact
  alias Crane.Routing
  alias Crane.Vendor.{HealthGate, PriceBook}
  alias Crane.VendorBudget

  @env_keys [
    :memory_lessons,
    :reflexion_holdout_percent,
    :reflexion_retrieval_fn,
    :routing_mode,
    :vendor_model_api_url,
    :vendor_model_api_key,
    :vendor_model_name,
    :vendor_model_http_fn
  ]

  @priced %{
    {:default, "test-model"} => %{
      unit: :per_mtok,
      input: {Decimal.new("1"), :USD},
      output: {Decimal.new("2"), :USD}
    }
  }

  setup do
    saved = Map.new(@env_keys, &{&1, Application.fetch_env(:crane, &1)})
    test = self()

    Application.put_env(:crane, :vendor_model_api_url, "https://vendor.example/chat/completions")
    Application.put_env(:crane, :vendor_model_api_key, "sk-test-key")
    Application.put_env(:crane, :vendor_model_name, "test-model")
    Application.put_env(:crane, :routing_mode, :remote_only)
    Application.delete_env(:crane, :reflexion_holdout_percent)

    Application.put_env(:crane, :reflexion_retrieval_fn, fn _goal, _opts ->
      send(test, :lessons_retrieved)

      {[
         %{
           principle: "For tasks like 'x', the sequence calculate -> done leads to success",
           principle_id: "principle-switch-test",
           source_job: "job-0",
           similarity: 0.9
         }
       ], %{semantic: true, coverage: {1, 1}, eligible: 1, candidates: 1, warmup: false}}
    end)

    Application.put_env(:crane, :vendor_model_http_fn, fn _url, _key, _payload ->
      send(test, :model_called)
      call = %{thought: "answer", tool: "done", params: %{"result" => "ok", "status" => "complete"}}

      {:ok, 200,
       Jason.encode!(%{
         "choices" => [%{"message" => %{"content" => Jason.encode!(call)}}],
         "usage" => %{"completion_tokens" => 9, "prompt_tokens" => 4}
       })}
    end)

    VendorBudget.disarm()
    PriceBook.configure(%{overrides: @priced})
    HealthGate.reset()
    Routing.reset()
    {:ok, _} = VendorBudget.arm(50, 60_000)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, {:ok, v}} -> Application.put_env(:crane, k, v)
        {k, :error} -> Application.delete_env(:crane, k)
      end)

      VendorBudget.disarm()
      PriceBook.reset()
      HealthGate.reset()
      Routing.reset()
    end)

    :ok
  end

  defp lesson_turns(job_id) do
    assert {:done, _} =
             LlmReact.handle_step(job_id, %{goal: "lessons test", max_steps: 5, channel: nil, step: 1})

    job_id
    |> ContextBuffer.get()
    |> Enum.filter(&(&1.role == "plan" and &1.meta[:tool_name] == "reflexion"))
  end

  defp job_id, do: "lessons-switch-#{System.unique_integer([:positive])}"

  test "on (the default): lessons are retrieved and shown" do
    Application.delete_env(:crane, :memory_lessons)
    assert Crane.Lessons.enabled?()
    assert [%{content: text}] = lesson_turns(job_id())
    assert_received :lessons_retrieved
    assert text =~ "LESSONS FROM PRIOR JOBS"
  end

  test "off: no retrieval and nothing shown; the job's only model call is its own step" do
    Application.put_env(:crane, :memory_lessons, false)
    refute Crane.Lessons.enabled?()
    assert [] == lesson_turns(job_id())
    refute_received :lessons_retrieved
    assert_received :model_called
    refute_received :model_called
  end

  test "off: no lesson is extracted after a job" do
    Application.put_env(:crane, :memory_lessons, false)
    id = job_id()
    ContextBuffer.push(id, "plan", "a finished step", %{step: 1, tool_name: "done"})
    assert :disabled == Crane.ContextWorker.extract_lesson(id)
    refute_received :model_called
  end

  test "on: extraction runs (a job with no context is declined by the extractor itself)" do
    Application.put_env(:crane, :memory_lessons, true)
    assert {:error, :no_context} == Crane.ContextWorker.extract_lesson(job_id())
  end
end
