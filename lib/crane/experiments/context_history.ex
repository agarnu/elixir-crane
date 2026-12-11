# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.ContextHistory do
  @moduledoc """
  Runs an interactive experiment that exercises Layer 2 context history for one generated job.
  It pushes 201 observation turns into the hot context buffer so that a cut occurs, then
  checks that chunks were written, that the buffer shrinks to the expected size, that a
  context summary turn is prepended on read, and that search and gap analysis return the
  expected results. Each check prints a PASS, WARN, or FAIL line to standard output. Before
  starting, it deletes any existing history files for its job ID under the configured history
  path.
  - run/0: executes all four test groups and returns :ok
  - Configuration: :context_history_path in the :crane application environment
  - Constants: a hot limit of 200 turns and a cut size of 50 turns
  """

  alias Crane.ContextBuffer
  alias Crane.ContextHistory

  require Logger

  @hot_limit 200
  @cut_size 50

  def run do
    IO.puts("\n=== Experiment: Layer 2 Context History ===\n")
    job_id = "hist-exp-#{System.system_time(:second)}"
    base = Application.get_env(:crane, :context_history_path, "/tmp/crane-context-history")
    File.rm(Path.join(base, "#{job_id}.jsonl"))
    File.rm(Path.join(base, "#{job_id}.meta.json"))
    ContextBuffer.clear(job_id)
    IO.puts("Test 1: Push #{@hot_limit + 1} turns and confirm cut fires...")

    Enum.each(1..(@hot_limit + 1), fn i ->
      fc = if rem(i, 20) == 0, do: :execution, else: nil

      ContextBuffer.push(job_id, "observation", "turn #{i}", %{
        step: i,
        tool_name: if(rem(i, 3) == 0, do: "echo", else: "llm_complete"),
        failure_class: fc
      })
    end)

    :timer.sleep(50)

    chunk_count = Crane.ContextHistory.chunk_count(job_id)
    hot_size = ContextBuffer.size(job_id)

    IO.puts("  chunk_count=#{chunk_count} hot_size=#{hot_size}")

    if chunk_count >= 1 do
      IO.puts("  [PASS] cut fired: Layer 2 has #{chunk_count} chunk(s)")
    else
      IO.puts("  [FAIL] expected ≥1 Layer 2 chunk")
    end

    if hot_size == @hot_limit - @cut_size + 1 do
      IO.puts("  [PASS] hot buffer size correct after cut (#{hot_size})")
    else
      IO.puts("  [WARN] hot buffer size=#{hot_size} (expected ~#{@hot_limit - @cut_size + 1})")
    end

    IO.puts("\nTest 2: get/1 prepends context_summary turn...")

    turns = ContextBuffer.get(job_id)
    first = List.first(turns)

    if first && first.role == "context_summary" do
      IO.puts("  [PASS] context_summary turn prepended")
      IO.puts("  summary: #{first.content}")
    else
      IO.puts("  [FAIL] no context_summary turn at head of get/1 result")
      IO.puts("  actual first role: #{inspect(first && first.role)}")
    end

    IO.puts("\nTest 3: search/2 filters by tool_name...")

    echo_chunks = ContextHistory.search(job_id, tool: "echo")
    IO.puts("  chunks containing 'echo': #{length(echo_chunks)}")

    if length(echo_chunks) >= 1 do
      IO.puts("  [PASS] search returned chunks with tool='echo'")
      IO.puts("  sample summary: #{hd(echo_chunks)["summary"]}")
    else
      IO.puts(
        "  [WARN] no chunks found with tool='echo' (may need more turns for cut to cover echo steps)"
      )
    end

    fail_chunks = ContextHistory.search(job_id, failure_class: :execution)
    IO.puts("  chunks containing failure_class='execution': #{length(fail_chunks)}")

    if length(fail_chunks) >= 1 do
      IO.puts("  [PASS] search returned chunks with failure_class='execution'")
    else
      IO.puts("  [WARN] no failure chunks found — cut may not have covered a failure turn yet")
    end

    IO.puts("\nTest 4: gap_analysis/1 returns tools never seen in Layer 2...")

    chunk_count = ContextHistory.chunk_count(job_id)
    gaps = ContextHistory.gap_analysis(job_id)
    all_tools = Crane.ExpertiseDirectoryServer.list_tools()
    IO.puts("  all registered tools: #{inspect(all_tools)}")
    IO.puts("  gaps (never appeared in Layer 2): #{inspect(gaps)}")

    known_absent = ["sleep", "fail", "add", "flaky", "loop_fail"]

    cond do
      length(gaps) == 0 and chunk_count == 0 ->
        IO.puts("  [WARN] no chunks written yet — gap_analysis returns [] (no history baseline)")

      Enum.any?(known_absent, &(&1 in gaps)) ->
        IO.puts("  [PASS] gap_analysis correctly identifies unexercised tools")

      true ->
        IO.puts("  [FAIL] expected unexercised tools in gaps, got: #{inspect(gaps)}")
    end

    IO.puts("\n=== Experiment complete ===\n")
    :ok
  end
end
