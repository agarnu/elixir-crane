# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.DoneStatusTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Jobs.DoneStatus

  describe "normalize/1" do
    test "the three vocabulary words, string or atom keys, any case" do
      assert DoneStatus.normalize(%{"status" => "complete"}) == "complete"
      assert DoneStatus.normalize(%{"status" => "Partial"}) == "partial"
      assert DoneStatus.normalize(%{"status" => " BLOCKED "}) == "blocked"
      assert DoneStatus.normalize(%{status: "blocked"}) == "blocked"
      assert DoneStatus.normalize(%{status: :partial}) == "partial"
    end

    test "the synonyms a small model reaches for" do
      assert DoneStatus.normalize(%{"status" => "done"}) == "complete"
      assert DoneStatus.normalize(%{"status" => "success"}) == "complete"
      assert DoneStatus.normalize(%{"status" => "incomplete"}) == "partial"
      assert DoneStatus.normalize(%{"status" => "pending"}) == "partial"
      assert DoneStatus.normalize(%{"status" => "failed"}) == "blocked"
      assert DoneStatus.normalize(%{"status" => "unable"}) == "blocked"
      assert DoneStatus.normalize(%{"status" => "denied"}) == "blocked"
    end

    test "missing, empty, unknown or non-string statuses are unstated — never complete" do
      assert DoneStatus.normalize(%{"result" => "x"}) == "unstated"
      assert DoneStatus.normalize(%{"status" => ""}) == "unstated"
      assert DoneStatus.normalize(%{"status" => "mostly"}) == "unstated"
      assert DoneStatus.normalize(%{"status" => true}) == "unstated"
      assert DoneStatus.normalize(%{"status" => 1}) == "unstated"
      assert DoneStatus.normalize(%{"status" => nil}) == "unstated"
      assert DoneStatus.normalize(nil) == "unstated"
      assert DoneStatus.normalize("complete") == "unstated"
    end
  end

  describe "claims_completion?/1" do
    test "complete and unstated are claims; partial and blocked are not" do
      assert DoneStatus.claims_completion?("complete")
      assert DoneStatus.claims_completion?("unstated")
      assert DoneStatus.claims_completion?(nil)
      refute DoneStatus.claims_completion?("partial")
      refute DoneStatus.claims_completion?("blocked")
    end
  end

  describe "actual_outcome/1" do
    test "a claim keeps the historical \"success\" label; honest endings get their own" do
      assert DoneStatus.actual_outcome("complete") == "success"
      assert DoneStatus.actual_outcome("unstated") == "success"
      assert DoneStatus.actual_outcome("partial") == "reported_partial"
      assert DoneStatus.actual_outcome("blocked") == "reported_blocked"
    end
  end

  describe "prompt_entry/0" do
    test "names every vocabulary word next to the field, and keeps result required" do
      entry = DoneStatus.prompt_entry()
      assert entry =~ "### done"
      assert entry =~ "status (string, required)"
      for word <- DoneStatus.vocabulary(), do: assert(entry =~ "\"#{word}\"")
      assert entry =~ "result (string, required)"
      assert entry =~ "as soon as you have the answer"
      refute entry =~ "counts against nothing"
    end

    test "is what LlmPrompt renders into the catalog" do
      catalog = Crane.LlmPrompt.format_tools([])
      assert String.ends_with?(catalog, DoneStatus.prompt_entry())
      refute catalog =~ "Signal that the task is complete"
    end
  end
end
