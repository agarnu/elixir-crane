# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LlmReactSourceCheckWiringTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Jobs.LlmReact
  alias Crane.Routing
  alias Crane.Vendor.{HealthGate, PriceBook}
  alias Crane.VendorBudget

  @env_keys [
    :routing_mode,
    :routing_preference,
    :routing_remote_profile,
    :routing_probe_local,
    :routing_local_probe_fn,
    :vendor_model_api_url,
    :vendor_model_api_key,
    :vendor_model_name,
    :vendor_model_http_fn,
    :source_check,
    :source_check_web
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

    Application.put_env(:crane, :vendor_model_api_url, "https://vendor.example/chat/completions")
    Application.put_env(:crane, :vendor_model_api_key, "sk-test-key")
    Application.put_env(:crane, :vendor_model_name, "anchor-model")
    Application.put_env(:crane, :routing_mode, :remote_only)
    Application.put_env(:crane, :source_check_web, false)

    VendorBudget.disarm()
    PriceBook.configure(%{overrides: @priced})
    HealthGate.reset()
    Routing.reset()
    {:ok, _} = VendorBudget.arm(100, 60_000)

    dir = Path.join(System.tmp_dir!(), "src-check-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    path = Path.join(dir, "memory-notes.md")

    File.write!(
      path,
      "Agents that retrieve past episodes answer long-horizon questions better than agents that only use their context window.\n"
    )

    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, path: path}
  end

  defp script_llm!(calls) do
    {:ok, agent} = Agent.start_link(fn -> calls end)

    Application.put_env(:crane, :vendor_model_http_fn, fn _url, _key, _payload ->
      call =
        Agent.get_and_update(agent, fn
          [last] -> {last, [last]}
          [head | rest] -> {head, rest}
        end)

      {:ok, 200,
       Jason.encode!(%{
         "choices" => [%{"message" => %{"content" => Jason.encode!(call)}}],
         "usage" => %{"completion_tokens" => 9, "prompt_tokens" => 4}
       })}
    end)
  end

  defp run_job(job_id, actor_id) do
    Enum.reduce_while(
      1..10,
      %{
        goal: "literature review: memory for agents",
        max_steps: 10,
        channel: nil,
        actor_id: actor_id
      },
      fn
        step, payload ->
          case LlmReact.handle_step(job_id, Map.put(payload, :step, step)) do
            {:continue, next} -> {:cont, next}
            {:done, result} -> {:halt, {:done, result}}
            {:retry, _} = other -> {:halt, other}
          end
      end
    )
  end

  defp report(path) do
    """
    1. Retrieval of past episodes helps long-horizon answers — #{path}: "Agents that retrieve past episodes answer long-horizon questions better"
    2. Retrieval doubles accuracy on every benchmark — #{path}: "retrieval doubles accuracy on every benchmark we tried"
    3. Hierarchical episodic memory graphs (Nguyen et al., arXiv:2313.04567).
    4. Reflection improves agents (general knowledge, unsourced).
    """
    |> String.trim()
  end

  defp run(actor_id, path) do
    script_llm!([
      %{thought: "read the provided notes", tool: "file_read", params: %{"path" => path}},
      %{
        thought: "report",
        tool: "done",
        params: %{"result" => report(path), "status" => "complete"}
      }
    ])

    job_id = "src-check-#{actor_id}-#{System.unique_integer([:positive])}"
    assert {:done, result} = run_job(job_id, actor_id)
    {job_id, result}
  end

  test "a researcher's report reaches BOTH readers labelled: true quote verified, fabricated quote and impossible id caught",
       %{path: path} do
    {job_id, result} = run("researcher", path)
    assert Map.has_key?(Crane.SourceClaims.files_read(Crane.ContextBuffer.get(job_id)), path)

    for text <- [result.result, delegated(job_id), replied(job_id)] do
      [l1, l2, l3, l4 | _] = String.split(text, "\n")
      assert l1 =~ "⟦source check: #{path} VERIFIED⟧"
      assert l2 =~ "⟦source check: #{path} MISMATCH⟧"
      assert l3 =~ "⟦source check: arXiv:2313.04567 NOT FOUND⟧"
      refute l4 =~ "⟦"
      assert text =~ "--- SOURCE CHECK"
      assert text =~ "the quoted text is NOT in it"
    end
  end

  test "the grader's verdict is identical with the check on and off — a label, not a grade", %{
    path: path
  } do
    {_, on} = run("researcher", path)
    Application.put_env(:crane, :source_check, false)
    {_, off} = run("researcher", path)

    refute off.result =~ "SOURCE CHECK"
    assert on.result =~ "SOURCE CHECK"

    for k <- [
          :evidence,
          :evidence_cause,
          :claimed,
          :report_verdict,
          :report_evidence,
          :report_support,
          :report_kind,
          :done_status
        ],
        do: assert(Map.get(on.verified, k) == Map.get(off.verified, k), "verification.#{k} moved")

    assert on.status == off.status
  end

  test "control: the same report from a non-researcher actor is untouched", %{path: path} do
    {_, result} = run("writer", path)
    assert result.result == report(path)
  end

  defp delegated(job_id) do
    {:ok, %{result: r}} = Crane.Tools.Delegate.extract_result(job_id)
    r
  end

  defp replied(job_id), do: Crane.Channels.Intake.extract_result(job_id)
end
