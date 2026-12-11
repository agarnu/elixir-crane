# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.JobQueueHeldIntentTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.JobQueue

  defp intent(overrides \\ %{}) do
    Map.merge(
      %{
        "kind" => "job_dispatch",
        "job_id" => "job-1",
        "type" => "llm_react",
        "payload" => %{"goal" => "x"},
        "handler" => "Elixir.Crane.Jobs.LlmReact",
        "max_steps" => 10,
        "causation_id" => nil,
        "correlation_id" => nil
      },
      overrides
    )
  end

  test "a well-formed intent resolves to a 0-arity dispatch" do
    assert {:ok, fun} = JobQueue.resolve_held_intent(intent())
    assert is_function(fun, 0)
  end

  test "an unknown kind is rejected" do
    assert {:error, :unrecognized_intent} =
             JobQueue.resolve_held_intent(%{"kind" => "something_else"})
  end

  test "a non-map is rejected rather than raising" do
    assert {:error, :unrecognized_intent} = JobQueue.resolve_held_intent(nil)
    assert {:error, :unrecognized_intent} = JobQueue.resolve_held_intent("job-1")
  end

  for {label, overrides} <- [
        {"missing job_id", %{"job_id" => nil}},
        {"blank job_id", %{"job_id" => ""}},
        {"non-string type", %{"type" => 42}},
        {"non-map payload", %{"payload" => "goal"}},
        {"non-integer max_steps", %{"max_steps" => "10"}},
        {"zero max_steps", %{"max_steps" => 0}}
      ] do
    test "malformed intent is rejected: #{label}" do
      assert {:error, :malformed_intent} =
               JobQueue.resolve_held_intent(intent(unquote(Macro.escape(overrides))))
    end
  end

  test "a handler naming a module that does not exist is rejected" do
    assert {:error, {:unknown_handler, _}} =
             JobQueue.resolve_held_intent(intent(%{"handler" => "Elixir.No.Such.Module.Here"}))
  end

  test "a handler naming a real module that is not a job handler is rejected" do
    assert {:error, {:not_a_job_handler, "Elixir.System"}} =
             JobQueue.resolve_held_intent(intent(%{"handler" => "Elixir.System"}))
  end

  test "a missing handler is rejected" do
    assert {:error, :missing_handler} =
             JobQueue.resolve_held_intent(intent(%{"handler" => nil}))
  end
end
