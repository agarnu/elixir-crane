# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LlmReactReflexionHoldoutTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.Jobs.LlmReact
  alias Crane.Routing
  alias Crane.Vendor.{HealthGate, PriceBook}
  alias Crane.VendorBudget

  @env_keys [
    :reflexion_holdout_percent,
    :reflexion_retrieval_fn,
    :routing_mode,
    :vendor_model_api_url,
    :vendor_model_api_key,
    :vendor_model_name,
    :vendor_model_http_fn
  ]

  @priced %{
    {:default, "anchor-model"} => %{
      unit: :per_mtok,
      input: {Decimal.new("1"), :USD},
      output: {Decimal.new("2"), :USD}
    }
  }

  setup do
    saved = Map.new(@env_keys, &{&1, Application.fetch_env(:crane, &1)})

    Application.put_env(:crane, :vendor_model_api_url, "https://vendor.example/chat/completions")
    Application.put_env(:crane, :vendor_model_api_key, "sk-test-key")
    Application.put_env(:crane, :vendor_model_name, "anchor-model")
    Application.put_env(:crane, :routing_mode, :remote_only)
    Application.delete_env(:crane, :reflexion_holdout_percent)

    Application.put_env(:crane, :reflexion_retrieval_fn, fn _goal, _opts ->
      {[
         %{
           principle: "For tasks like 'x', the sequence calculate -> done leads to success",
           principle_id: "principle-holdout-test",
           source_job: "job-0",
           similarity: 0.9
         }
       ], %{semantic: true, coverage: {1, 1}, eligible: 1, candidates: 1, warmup: false}}
    end)

    Application.put_env(:crane, :vendor_model_http_fn, fn _url, _key, _payload ->
      call = %{
        thought: "answer",
        tool: "done",
        params: %{"result" => "ok", "status" => "complete"}
      }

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

  defp reflexion_turns(job_id) do
    assert {:done, _} =
             LlmReact.handle_step(job_id, %{
               goal: "holdout test",
               max_steps: 5,
               channel: nil,
               step: 1
             })

    ContextBuffer.get_job_meta(job_id)

    job_id
    |> ContextBuffer.get()
    |> Enum.filter(&(&1.role == "plan" and &1.meta[:tool_name] == "reflexion"))
  end

  test "default (0): the principles are injected as before" do
    assert [%{content: text, meta: %{principle_sources: ["principle-holdout-test"]}}] =
             reflexion_turns("holdout-off-#{System.unique_integer([:positive])}")

    assert text =~ "LESSONS FROM PRIOR JOBS"
  end

  test "100: the job runs without them" do
    Application.put_env(:crane, :reflexion_holdout_percent, 100)
    assert [] == reflexion_turns("holdout-on-#{System.unique_integer([:positive])}")
  end

  test "assignment is a pure function of the job id, and roughly the configured share" do
    refute LlmReact.reflexion_holdout?("job-1")

    Application.put_env(:crane, :reflexion_holdout_percent, 50)
    ids = for i <- 1..2_000, do: "job-#{i}-abc"
    arm = Enum.filter(ids, &LlmReact.reflexion_holdout?/1)
    assert arm == Enum.filter(ids, &LlmReact.reflexion_holdout?/1)
    assert length(arm) in 850..1_150
    Application.put_env(:crane, :reflexion_holdout_percent, "50")
    refute Enum.any?(ids, &LlmReact.reflexion_holdout?/1)
  end
end
