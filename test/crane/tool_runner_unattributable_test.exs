# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ToolRunnerUnattributableTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ToolRunner

  defmodule Bogus do
    @behaviour Crane.Tool
    def manifest, do: Crane.Tool.Manifest.new(reach: [:pure])
    def describe, do: %{name: "bogus", capabilities: [], description: "", params: []}
    def execute(_), do: {:error, :some_class_nobody_declared, "nope"}
  end

  test "a real identity refusal reaches the caller AS the policy class, with the tool's own sentence" do
    job = "job-unattr-#{System.unique_integer([:positive])}"

    assert {:error, :unattributable, msg} =
             ToolRunner.call(job, "cast_position", %{
               "pipeline" => "pipe-none",
               "position" => "assent"
             })

    assert msg =~ "actor"
    refute msg =~ "unexpected:"
  end

  test "CONTROL: an atom outside the whitelist still falls to :malformed_output — the list discriminates" do
    job = "job-unattr-ctl-#{System.unique_integer([:positive])}"

    assert {:error, :malformed_output, "unexpected: " <> _} =
             ToolRunner.run(job, "bogus", Bogus, %{}, gate: false)
  end

  test "exit code 12, non-retryable (a retry in the same job cannot grow an identity)" do
    assert ToolRunner.exit_code(:unattributable) == 12
    refute ToolRunner.retryable?(12)
    assert ToolRunner.exit_code(:execution) == 5
  end
end
