# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.GlobalSoulEffortIncentiveTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS

  @soul_path Path.join([__DIR__, "..", "..", "priv", "global", "soul.md"])
  defp sync_directory, do: :sys.get_state(EDS)

  defp soul, do: File.read!(@soul_path)

  describe "credibility mechanism (positive control for the soul's claim)" do
    test "record_outcome moves credibility by exactly the constants the soul quotes" do
      actor = "effort-incentive-probe-#{System.unique_integer([:positive])}"
      domain = "probe-domain"
      assert EDS.get_credibility(actor, domain) == 0.5

      EDS.record_outcome(actor, domain, :failure)
      sync_directory()
      after_failure = EDS.get_credibility(actor, domain)

      EDS.record_outcome(actor, domain, :success)
      sync_directory()
      after_success = EDS.get_credibility(actor, domain)
      assert after_failure == 0.35, "expected -0.15 degrade, got #{after_failure}"
      assert after_success == 0.45, "expected +0.10 reinforce, got #{after_success}"
    end

    test "a :partial outcome is neutral — the Signaling section's promise for 'partial'" do
      actor = "effort-incentive-partial-#{System.unique_integer([:positive])}"
      domain = "probe-domain"

      EDS.record_outcome(actor, domain, :partial)
      sync_directory()

      assert EDS.get_credibility(actor, domain) == 0.5
    end
  end

  describe "no done-status → credibility path exists" do
    defp writes_credibility?(module) do
      module.module_info(:compile)[:source]
      |> to_string()
      |> File.read!()
      |> String.contains?("record_outcome")
    end

    test "the report/done-grading modules contain no credibility write" do
      for module <- [
            Crane.Jobs.DoneStatus,
            Crane.Jobs.ReportCheck,
            Crane.Jobs.VerificationGate,
            Crane.Jobs.ReportPolicy
          ] do
        refute writes_credibility?(module),
               "#{inspect(module)} now writes credibility — the global soul (v8) tells every " <>
                 "actor its done status never moves its score. Either revert that wiring, or " <>
                 "amend priv/global/soul.md's Governance section to match."
      end
    end

    test "positive control: the same detector finds the one module that does write it" do
      assert writes_credibility?(Crane.Jobs.LlmReact),
             "detector is broken — LlmReact genuinely calls record_outcome/3 " <>
               "(record_routing_outcome/4), so this must be true"
    end

    test "the done branch short-circuits before the routing-outcome call" do
      src = Crane.Jobs.LlmReact.module_info(:compile)[:source] |> to_string() |> File.read!()

      done_branch = :binary.match(src, ~s(      "done" ->)) |> elem(0)
      routing_call = :binary.match(src, "record_routing_outcome(job_id, tool_name") |> elem(0)

      assert done_branch < routing_call,
             "the \"done\" case arm must precede the tool-routing arm that records credibility"
    end
  end

  describe "priv/global/soul.md v8" do
    test "version was bumped — an unbumped edit is silently not adopted at boot" do
      assert soul() =~ ~r/^version:\s*(\d+)/m
      [[_, v]] = Regex.scan(~r/^version:\s*(\d+)/m, soul())

      assert String.to_integer(v) >= 8,
             "version must exceed the ledger head shipped with v7, or Crane.GlobalSoul " <>
               "leaves the governed text in force and this change does nothing"
    end

    test "Governance states what credibility attaches to, and what it does not" do
      s = soul()
      assert s =~ "+0.10 success, -0.15 failure"
      assert s =~ "observed outcome of work routed to an actor"
      assert s =~ "Your own done status never moves it"
      assert s =~ ~s(reporting "blocked" or "partial" honestly costs you no credibility)
    end

    test "Protocol no longer primes scarcity, and states the converse of 'done as soon as'" do
      s = soul()
      refute s =~ "Budget is limited."
      assert s =~ "Call done when the goal is met, and not before"
      assert s =~ "the goal is not met: do that first"
      assert s =~ ~s("blocked" with the reason is a correct ending, not a failure)
      assert s =~ "Never repeat identical calls"
      assert s =~ ~s(Then "thought": weigh them against what you already hold, under 30 words.)
    end

    test "the Signaling section's honest-reporting promise is untouched" do
      assert soul() =~ ~s(an honest "blocked" or "partial" counts against nothing)
    end
  end
end
