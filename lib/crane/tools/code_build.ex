# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CodeBuild do
  @moduledoc """
  Implements the code_build tool, which compiles a change to crane's own source and runs its
  tests in a sandboxed copy of the running build. It accepts a draft as files (edits, full
  content, or deletes) or as the recorded files of a filed proposal. It applies nothing; the
  result is an evidence record with a build id for propose_code_change or code_review.

  - execute/1 validates the parameters and calls the builder, returning retryable errors when
    a build is busy or memory is low.
  - render/1 shapes the compile, test, baseline, control, policy class, findings and output
    tail into the returned map, with next-step guidance.
  - describe/0 declares the tool name, capabilities and parameters (files, proposal_id,
    tests).
  - manifest/0 declares the tool's reach and its sandbox note.
  """
  @behaviour Crane.Tool

  alias Crane.{Code.Builder, ContextBuffer}
  alias Crane.Governance.CodeProposal

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:code_build, :eventlog_append],
      note:
        "a sandboxed compile+test (Landlock, workspace-only writes, no TCP, scrubbed env); output is a record; applies nothing"
    )
  end

  @impl true
  def describe do
    %{
      name: "code_build",
      capabilities: ["code-build", "code-test", "self-modification-evidence"],
      description:
        "Compile a change to crane's own source and run its tests in a sandboxed copy of the running build. " <>
          "Pass files (the draft) or proposal_id (rebuild a filed proposal's recorded bytes). For an existing " <>
          "file send {path, edits: [{old, new}]}: old is exact text the file has now, unique in it (read it " <>
          "with source_read first). content is for a NEW file or a full rewrite and must be the FULL text (a " <>
          "fragment sent as content REPLACES the file and deletes its modules); {path, delete: true} removes " <>
          "one. tests: omit for the test files naming the changed modules, a list of paths, or 'none'. Returns " <>
          "a build id (cb-…) with compile result, tests run (tests.ran false = NO tests ran), passed/failed, " <>
          "policy class and checks (module_removed, no_tests_selected), and a control (the change's tests without " <>
          "its lib/ change; red = they show the fix) — evidence for propose_code_change " <>
          "(build_id) or code_review. Applies nothing. Compiling and testing take time; one build at a time.",
      params: [
        %{
          name: "files",
          type: "array",
          required: false,
          description:
            "[{path, edits: [{old, new}]} (existing file) | {path, content: '<FULL new file text>'} (new file or rewrite) | {path, delete: true}], ≤20 files",
          default: nil
        },
        %{
          name: "proposal_id",
          type: "string",
          required: false,
          description: "cp-… — rebuild a filed proposal's own bytes",
          default: nil
        },
        %{
          name: "tests",
          type: "array",
          required: false,
          description: "test paths to run, or ['none']; default: auto-selected",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    with {:ok, files, proposal_id} <- files_of(params) do
      opts = [
        by: actor(params),
        proposal_id: proposal_id,
        tests: tests_opt(Map.get(params, "tests"))
      ]

      case Builder.build(files, opts) do
        {:ok, r} ->
          {:ok, render(r)}

        {:error, {:builder_busy, other}} ->
          {:error, :execution,
           "another build (#{other}) is running; one build at a time — retry when it ends"}

        {:error, {:insufficient_memory, free, need}} ->
          {:error, :execution,
           "not enough free memory in crane's container for a build (#{free} MB free, #{need} MB needed); retry later"}

        {:error, reason} ->
          {:error, :execution, "code_build refused: #{inspect(reason)}"}
      end
    end
  end

  defp files_of(%{"proposal_id" => id}) when is_binary(id) do
    case CodeProposal.fetch(id) do
      {:ok, p} -> {:ok, p["files"], id}
      {:error, :not_found} -> {:error, :schema, "no proposal #{inspect(id)}"}
    end
  end

  defp files_of(%{"files" => files}) when is_list(files) and files != [], do: {:ok, files, nil}
  defp files_of(_), do: {:error, :schema, "pass 'files' (a non-empty list) or 'proposal_id'"}

  defp tests_opt(nil), do: :auto
  defp tests_opt(["none"]), do: :none
  defp tests_opt("none"), do: :none
  defp tests_opt(l) when is_list(l), do: Enum.filter(l, &is_binary/1)
  defp tests_opt(_), do: :auto

  @doc false
  def render(r) do
    t = r["tests"] || %{}
    checks = r["checks"] || %{"concerns" => [], "findings" => []}
    ran = (t["files"] || []) != []

    %{
      build_id: r["id"],
      status: r["status"],
      compile: Map.take(r["compile"], ["exit_code", "ms", "warnings", "undefined"]),
      tests:
        t
        |> Map.take(["files", "tests", "failures", "failed", "excluded", "capped", "ms"])
        |> Map.put("ran", ran),
      baseline: r["baseline"],
      control: control_view(r["control"]),
      class: r["policy"]["class"],
      concerns: r["policy"]["concerns"] ++ checks["concerns"],
      findings: r["policy"]["findings"] ++ checks["findings"],
      output_tail: (t["tail"] || r["compile"]["tail"] || "") |> String.slice(-2_500, 2_500),
      next: control_line(r["control"]) <> capped_line(t["capped"]) <> next_line(r, ran, checks)
    }
  end

  defp capped_line(n) when is_integer(n) and n > 0,
    do:
      "#{n} selected test file(s) did NOT run (the cap is #{length_cap()} per build; the change's own tests and its " <>
        "module's namesakes run first): pass tests: [paths] to run others. "

  defp capped_line(_), do: ""

  defp length_cap, do: Builder.max_test_files()

  defp control_view(%{"ran" => true} = c),
    do: Map.take(c, ["ran", "red", "kind", "files", "capped", "tests", "failures", "failed"])

  defp control_view(%{"ran" => false} = c), do: Map.take(c, ["ran", "why"])
  defp control_view(_), do: nil

  defp control_line(%{"ran" => true, "kind" => "green"}),
    do:
      "CONTROL GREEN: the change's tests also pass WITHOUT its lib/ change, so they do not show the fix. " <>
        "A test that fails on the current code and passes with the change is what makes the evidence. "

  defp control_line(%{"ran" => true, "red" => true, "kind" => kind} = c),
    do:
      "CONTROL RED (#{kind}#{if c["failures"], do: ", #{c["failures"]} failing", else: ""}): the change's tests fail " <>
        "without its lib/ change, so they show it. "

  defp control_line(%{"ran" => false, "why" => "no test file in the change"}),
    do:
      "CONTROL NOT RUN: no test in the change exercises it; the tests that ran are existing ones. Add a test that " <>
        "fails on the current code and passes with the change. "

  defp control_line(%{"ran" => false, "why" => why}), do: "Control not run (#{why}). "
  defp control_line(_), do: ""

  defp next_line(r, ran, checks) do
    base =
      "evidence only — nothing was applied. File it with propose_code_change (build_id: #{r["id"]}), or, as a " <>
        "reviewer, record code_review with this build_id."

    removed = for %{"kind" => "module_removed", "text" => m} <- checks["findings"], do: m

    cond do
      not ran and r["status"] in ["compiled"] ->
        "NO TESTS RAN (tests.files is empty): this record proves the tree compiles, nothing about behaviour. " <>
          "Do not report tests as passed. Pass tests: [paths] to run some, or change the files so their modules are named. " <>
          removed_line(removed) <> base

      removed != [] ->
        removed_line(removed) <> base

      true ->
        base
    end
  end

  defp removed_line([]), do: ""

  defp removed_line(mods),
    do:
      "MODULE REMOVED: the new content no longer defines #{Enum.join(mods, ", ")} — if you meant to edit the file, send its FULL text. "

  defp actor(params) do
    with job when is_binary(job) <- Map.get(params, "__job_id__"),
         %{actor_id: a} when is_binary(a) <- ContextBuffer.get_job_meta(job) do
      a
    else
      _ -> nil
    end
  catch
    :exit, _ -> nil
  end
end
