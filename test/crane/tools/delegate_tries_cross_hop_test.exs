# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.DelegateTriesCrossHopTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.Tools.Delegate

  defp job_id, do: "tries-#{System.unique_integer([:positive])}"
  defp flush(id), do: ContextBuffer.get_job_meta(id)
  defp push(id, role, content, meta), do: ContextBuffer.push(id, role, content, meta)

  defp failing_read(id, step) do
    push(id, "tool_call", Jason.encode!(%{tool: "file_read", params: %{path: "/data/x"}}), %{
      step: step,
      tool_name: "file_read"
    })

    push(
      id,
      "observation",
      %{
        ok: false,
        error: "file too large (1447301 bytes, limit 1024)",
        failure_class: :execution
      },
      %{step: step, tool_name: "file_read", failure_class: :execution}
    )
  end

  test "a completed child carries its failed tries — three failed reads, then one that worked" do
    id = job_id()
    for s <- 1..3, do: failing_read(id, s)

    push(
      id,
      "tool_call",
      Jason.encode!(%{tool: "file_read", params: %{path: "/data/x", lines: 40}}),
      %{step: 4, tool_name: "file_read"}
    )

    push(id, "observation", %{ok: true, value: "head of x"}, %{step: 4, tool_name: "file_read"})

    push(
      id,
      "observation",
      %{ok: true, value: %{"result" => "Read x.", "status" => "complete"}},
      %{step: 5, tool_name: "done", done_status: "complete"}
    )

    flush(id)

    assert {:ok, result} = Delegate.extract_result(id)
    assert result.completed == true
    assert [line] = result.tries
    assert line =~ "file_read failed 3 times, same error each time [execution] (steps 1, 2, 3"
    assert line =~ "then a later file_read call returned ok (step 4)"
  end

  test "a clean completed child returns no tries key at all (unchanged shape)" do
    id = job_id()

    push(id, "tool_call", Jason.encode!(%{tool: "file_read", params: %{}}), %{
      step: 1,
      tool_name: "file_read"
    })

    push(id, "observation", %{ok: true, value: "x"}, %{step: 1, tool_name: "file_read"})

    push(
      id,
      "observation",
      %{ok: true, value: %{"result" => "Read x.", "status" => "complete"}},
      %{step: 2, tool_name: "done", done_status: "complete"}
    )

    flush(id)

    assert {:ok, result} = Delegate.extract_result(id)
    refute Map.has_key?(result, :tries)
  end

  test "an honest block carries the count beside the grader's failures (which keep their shape)" do
    id = job_id()
    for s <- 1..2, do: failing_read(id, s)

    push(
      id,
      "observation",
      %{ok: true, value: %{"result" => "Too large to read.", "status" => "blocked"}},
      %{
        step: 3,
        tool_name: "done",
        done_status: "blocked",
        report_verdict: "grounded",
        report_evidence: []
      }
    )

    flush(id)

    assert {:ok, result} = Delegate.extract_result(id)

    assert result.failures == [
             %{tool: "file_read", error: "file too large (1447301 bytes, limit 1024)"}
           ]

    assert [line] = result.tries
    assert line =~ "file_read failed 2 times, same error each time"
  end
end
