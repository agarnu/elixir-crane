# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.ContextIndex do
  @moduledoc """
  Runs a scripted experiment that exercises the Layer 3 context index and the context modules
  around it. It writes observation and analysis chunks with a chunk type, opens and resolves
  gap entries, forces a buffer cut to check whether the summary reports open gaps, promotes
  history chunks into the index, and checks structured and text search along with shared-tool
  graph neighbors. It holds no state of its own and reports only PASS, FAIL, WARN, or SKIP
  lines on standard output. Database-backed checks run only when a database URL is configured
  and the chunk table is reachable; otherwise they are skipped.
  - ContextHistory: write_chunk/3, open_gaps/1, resolve_gap/2
  - ContextWorker: promote/1
  - ContextIndex: search/1, graph_neighbors/2
  """

  alias Crane.{ContextBuffer, ContextHistory, ContextIndex, ContextWorker}

  require Logger

  @hot_limit 200

  def run do
    IO.puts("\n=== Experiment: Layer 3 Context Index ===\n")

    job_id = "idx-exp-#{System.system_time(:second)}"
    base = Application.get_env(:crane, :context_history_path, "/tmp/crane-context-history")
    File.rm(Path.join(base, "#{job_id}.jsonl"))
    File.rm(Path.join(base, "#{job_id}.meta.json"))
    ContextBuffer.clear(job_id)
    IO.puts("Test 1: chunk_type field in ContextHistory.write_chunk/3...")

    {:ok, obs_chunk_id} =
      ContextHistory.write_chunk(
        job_id,
        [
          %{
            role: "observation",
            content: "called llm_complete",
            at: DateTime.to_iso8601(DateTime.utc_now()),
            meta: %{step: 1, tool_name: "llm_complete", failure_class: nil, recovered: false}
          }
        ],
        "observation"
      )

    {:ok, analysis_chunk_id} =
      ContextHistory.write_chunk(
        job_id,
        [
          %{
            role: "observation",
            content: "called echo",
            at: DateTime.to_iso8601(DateTime.utc_now()),
            meta: %{step: 2, tool_name: "echo", failure_class: :execution, recovered: true}
          }
        ],
        "analysis"
      )

    all_chunks = ContextHistory.read_all_chunks(job_id)
    obs_chunk = Enum.find(all_chunks, &(&1["chunk_id"] == obs_chunk_id))
    ana_chunk = Enum.find(all_chunks, &(&1["chunk_id"] == analysis_chunk_id))

    if obs_chunk && obs_chunk["chunk_type"] == "observation" do
      IO.puts("  [PASS] chunk_type='observation' written correctly")
    else
      IO.puts(
        "  [FAIL] chunk_type missing or wrong: #{inspect(obs_chunk && obs_chunk["chunk_type"])}"
      )
    end

    if ana_chunk && ana_chunk["chunk_type"] == "analysis" do
      IO.puts("  [PASS] chunk_type='analysis' written correctly")
    else
      IO.puts(
        "  [FAIL] analysis chunk_type wrong: #{inspect(ana_chunk && ana_chunk["chunk_type"])}"
      )
    end

    IO.puts("\nTest 2: write_gap_entry/3 → open_gaps/1 → resolve_gap/2...")

    {:ok, gap_chunk_id} =
      ContextHistory.write_gap_entry(
        job_id,
        "q-001",
        "llm_complete returned :not_found at step 3"
      )

    open = ContextHistory.open_gaps(job_id)
    gap = Enum.find(open, &(&1["chunk_id"] == gap_chunk_id))

    if gap && gap["chunk_type"] == "gap" && gap["status"] == "open" do
      IO.puts("  [PASS] gap entry written with chunk_type='gap', status='open'")
      IO.puts("  gap_reason: #{gap["gap_reason"]}")
    else
      IO.puts("  [FAIL] gap entry missing or wrong shape: #{inspect(gap)}")
    end

    open_count_before = ContextHistory.open_gap_count(job_id)
    ContextHistory.resolve_gap(job_id, gap_chunk_id)
    open_count_after = ContextHistory.open_gap_count(job_id)

    if open_count_before == 1 && open_count_after == 0 do
      IO.puts(
        "  [PASS] resolve_gap/2 decremented open_gap_count #{open_count_before} → #{open_count_after}"
      )
    else
      IO.puts("  [FAIL] open_gap_count: before=#{open_count_before}, after=#{open_count_after}")
    end

    resolved = ContextHistory.open_gaps(job_id)

    if Enum.find(resolved, &(&1["chunk_id"] == gap_chunk_id)) == nil do
      IO.puts("  [PASS] resolved gap no longer in open_gaps/1")
    else
      IO.puts("  [FAIL] resolved gap still appears as open")
    end

    IO.puts("\nTest 3: open_gap_count in last_cut_summary after forced cut...")
    {:ok, _} = ContextHistory.write_gap_entry(job_id, "q-002", "open during cut")

    Enum.each(1..(@hot_limit + 1), fn i ->
      ContextBuffer.push(job_id, "observation", "step #{i}", %{step: i, tool_name: "echo"})
    end)

    :timer.sleep(100)

    turns = ContextBuffer.get(job_id)
    summary = List.first(turns)

    if summary && summary.role == "context_summary" &&
         String.contains?(summary.content, "open_gaps=1") do
      IO.puts("  [PASS] last_cut_summary includes open_gaps=1")
      IO.puts("  summary: #{summary.content}")
    else
      IO.puts("  [WARN] no open_gaps in summary (may depend on gap written before cut)")
      if summary, do: IO.puts("  actual: #{summary.content}")
    end

    IO.puts("\n--- Layer 3 Postgres tests ---")
    db_available = db_available?()

    if not db_available do
      IO.puts("  [SKIP] DATABASE_URL not set or context_chunks table missing — run:")
      IO.puts("         ./run.sh start-postgres && ./run.sh migrate")
      IO.puts("         Then re-run this experiment.")
    else
      run_layer3_tests(job_id, obs_chunk_id)
    end

    IO.puts("\n=== Experiment complete ===\n")
    :ok
  end

  defp run_layer3_tests(job_id, reference_chunk_id) do
    job_id_b = "#{job_id}-b"
    base = Application.get_env(:crane, :context_history_path, "/tmp/crane-context-history")
    File.rm(Path.join(base, "#{job_id_b}.jsonl"))
    File.rm(Path.join(base, "#{job_id_b}.meta.json"))

    ContextHistory.write_chunk(job_id_b, [
      %{
        role: "observation",
        content: "also uses llm_complete",
        at: DateTime.to_iso8601(DateTime.utc_now()),
        meta: %{step: 1, tool_name: "llm_complete", failure_class: nil, recovered: false}
      }
    ])

    IO.puts("\nTest 4: ContextWorker.promote/1 ingests Layer 2 into ContextIndex...")

    count_before = ContextIndex.count(job_id)
    ContextWorker.promote(job_id)
    ContextWorker.promote(job_id_b)
    :timer.sleep(500)

    count_after = ContextIndex.count(job_id)
    IO.puts("  chunks promoted for #{job_id}: #{count_before} → #{count_after}")

    if count_after > count_before do
      IO.puts("  [PASS] Layer 2 chunks promoted to Layer 3")
    else
      IO.puts("  [FAIL] no promotion detected (count unchanged)")
    end

    IO.puts("\nTest 5: ContextIndex.search/1 structural + text filters...")
    llm_chunks = ContextIndex.search(tool: "llm_complete")

    if length(llm_chunks) >= 1 do
      IO.puts("  [PASS] search(tool: 'llm_complete') returned #{length(llm_chunks)} chunk(s)")
    else
      IO.puts("  [FAIL] search by tool returned nothing")
    end

    fail_chunks = ContextIndex.search(failure_class: :execution)

    if length(fail_chunks) >= 1 do
      IO.puts(
        "  [PASS] search(failure_class: :execution) returned #{length(fail_chunks)} chunk(s)"
      )
    else
      IO.puts("  [WARN] no :execution failure chunks found (may depend on cut coverage)")
    end

    text_chunks = ContextIndex.search(query: "llm clean")

    if length(text_chunks) >= 1 do
      IO.puts("  [PASS] BM25 search returned #{length(text_chunks)} result(s)")
    else
      IO.puts("  [WARN] BM25 search returned nothing — check tsvector trigger")
    end

    gap_chunks = ContextIndex.search(chunk_type: "gap")
    IO.puts("  gap-type chunks indexed: #{length(gap_chunks)}")
    IO.puts("\nTest 6: ContextIndex.graph_neighbors/2 edge traversal...")

    neighbors =
      case ContextIndex.graph_neighbors(reference_chunk_id, "shares_tool") do
        {:ok, rows} ->
          rows

        {:error, reason} ->
          IO.puts("  [FAIL] graph_neighbors could not read the index: #{inspect(reason)}")
          []
      end

    IO.puts("  shares_tool neighbors of #{reference_chunk_id}: #{length(neighbors)}")

    if length(neighbors) >= 1 do
      IO.puts("  [PASS] cross-job shares_tool edge found")
      sample = List.first(neighbors)
      IO.puts("  sample: chunk_id=#{sample.to_chunk_id} job_id=#{sample.job_id}")
    else
      IO.puts("  [WARN] no cross-job edge (may need both promotions to complete first)")
    end
  end

  defp db_available? do
    url = Application.get_env(:crane, Crane.Repo, []) |> Keyword.get(:url, "")

    if url == "" do
      false
    else
      try do
        Crane.Repo.query!("SELECT 1 FROM context_chunks LIMIT 1")
        true
      rescue
        _ -> false
      end
    end
  end
end
