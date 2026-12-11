# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.PermissionTableTest do
  @moduledoc false
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Crane.Governance.PermissionTable

  defp fm(fields) do
    body = fields |> Enum.map(fn {k, v} -> "#{k}: #{v}" end) |> Enum.join("\n")
    "---\n#{body}\n---\n\nBody unchanged.\n"
  end

  describe "rule_for/1 and tier_for/1" do
    test "T0 immutable fields" do
      assert PermissionTable.tier_for("id") == :t0
      assert PermissionTable.tier_for("module") == :t0
      assert PermissionTable.rule_for("id").self_proposal == :blocked
    end

    test "T1 system-managed fields" do
      for field <-
            ~w(version stable fork_of supersedes promoted_at maintained_by updated_at handler) do
        assert PermissionTable.tier_for(field) == :t1
        assert PermissionTable.rule_for(field).self_proposal == :blocked
      end
    end

    test "T2 governance-required fields" do
      assert PermissionTable.tier_for("type") == :t2
      assert PermissionTable.tier_for("capabilities") == :t2
      assert PermissionTable.tier_for("role") == :t2
      assert PermissionTable.tier_for("agency_level") == :t2
      assert PermissionTable.tier_for("status") == :t2

      assert PermissionTable.rule_for("type").self_proposal == :allowed
      assert PermissionTable.rule_for("capabilities").self_proposal == :allowed
      assert PermissionTable.rule_for("role").self_proposal == :allowed
      assert PermissionTable.rule_for("agency_level").self_proposal == :blocked
      assert PermissionTable.rule_for("status").self_proposal == :directional
    end

    test "T3 standard-quorum fields" do
      assert PermissionTable.tier_for("tags") == :t3
      assert PermissionTable.rule_for("tags").self_proposal == :allowed
      assert PermissionTable.tier_for("neighborhood") == :t3
      assert PermissionTable.tier_for("confidence_scores") == :t3
      assert PermissionTable.rule_for("confidence_scores").self_proposal == :blocked
    end

    test "T4 trivial fields" do
      for field <-
            ~w(votes agency_votes branch_preferences model_profile platform media_supported) do
        assert PermissionTable.tier_for(field) == :t4
        assert PermissionTable.rule_for(field).self_proposal == :allowed
      end
    end

    test "accepts atom field names too" do
      assert PermissionTable.tier_for(:capabilities) == :t2
    end

    test "unknown field defaults to t2/allowed and logs a warning" do
      log =
        capture_log(fn ->
          assert PermissionTable.tier_for("some_brand_new_field") == :t2
        end)

      assert log =~ "unknown frontmatter field"
      assert log =~ "some_brand_new_field"
    end
  end

  describe "status_tier/2" do
    test "self-demotion to idle/offline is t4 (trivial)" do
      assert PermissionTable.status_tier("active", "idle") == :t4
      assert PermissionTable.status_tier("active", "offline") == :t4
      assert PermissionTable.status_tier(nil, "offline") == :t4
    end

    test "anything else (activation, external set) is t2 (governance)" do
      assert PermissionTable.status_tier("offline", "active") == :t2
      assert PermissionTable.status_tier(nil, "active") == :t2
      assert PermissionTable.status_tier("idle", "shadow") == :t2
    end
  end

  describe "self_dealing?/3" do
    test "blocks agency_level self-proposal" do
      assert PermissionTable.self_dealing?("agency_level", "actor-a", "actor-a")
      refute PermissionTable.self_dealing?("agency_level", "actor-b", "actor-a")
    end

    test "blocks confidence_scores self-proposal" do
      assert PermissionTable.self_dealing?("confidence_scores", "actor-a", "actor-a")
      refute PermissionTable.self_dealing?("confidence_scores", "actor-b", "actor-a")
    end

    test "blocks immutable fields (id, module) as self-dealing too, when proposer == actor" do
      assert PermissionTable.self_dealing?("id", "actor-a", "actor-a")
      assert PermissionTable.self_dealing?("module", "actor-a", "actor-a")
    end

    test "allows self-proposal for capabilities/tags/votes" do
      refute PermissionTable.self_dealing?("capabilities", "actor-a", "actor-a")
      refute PermissionTable.self_dealing?("tags", "actor-a", "actor-a")
      refute PermissionTable.self_dealing?("votes", "actor-a", "actor-a")
    end

    test "directional field (status) is never flagged by the 3-arg helper alone" do
      refute PermissionTable.self_dealing?("status", "actor-a", "actor-a")
    end
  end

  describe "classify_severity/1" do
    test "empty change set is low" do
      assert PermissionTable.classify_severity(%{}) == :low
      assert PermissionTable.classify_severity([]) == :low
    end

    test "T3/T4 fields are low" do
      assert PermissionTable.classify_severity(%{"tags" => 1}) == :low
      assert PermissionTable.classify_severity(["neighborhood"]) == :low
      assert PermissionTable.classify_severity([:votes]) == :low
    end

    test "T0-T2 fields are high" do
      assert PermissionTable.classify_severity(%{"id" => 1}) == :high
      assert PermissionTable.classify_severity(%{"agency_level" => 1}) == :high
      assert PermissionTable.classify_severity(["capabilities"]) == :high
    end

    test "highest tier among mixed changes wins" do
      assert PermissionTable.classify_severity(%{"tags" => 1, "agency_level" => 1}) == :high
    end
  end

  describe "check_merge/4" do
    test "blocks self-dealing on agency_level" do
      stable = fm([{"id", "actor-x"}, {"agency_level", 0}])
      branch = fm([{"id", "actor-x"}, {"agency_level", 4}, {"maintained_by", ~s("actor-x")}])

      assert {:error, {:self_dealing, fields}} =
               PermissionTable.check_merge(stable, branch, "actor-x", "actor-x")

      assert "agency_level" in fields
    end

    test "blocks self-dealing on confidence_scores" do
      stable = fm([{"id", "actor-x"}, {"confidence_scores", "0.5"}])
      branch = fm([{"id", "actor-x"}, {"confidence_scores", "0.99"}])

      assert {:error, {:self_dealing, fields}} =
               PermissionTable.check_merge(stable, branch, "actor-x", "actor-x")

      assert "confidence_scores" in fields
    end

    test "does not block the same change when proposer differs from subject" do
      stable = fm([{"id", "actor-x"}, {"agency_level", 0}])
      branch = fm([{"id", "actor-x"}, {"agency_level", 1}])

      assert {:ok, :t2} = PermissionTable.check_merge(stable, branch, "actor-y", "actor-x")
    end

    test "blocks immutable field changes (id) regardless of proposer" do
      stable = fm([{"id", "actor-x"}])
      branch = fm([{"id", "actor-x-renamed"}])

      assert {:error, {:immutable_field_changed, fields}} =
               PermissionTable.check_merge(stable, branch, "actor-y", "actor-x")

      assert "id" in fields
    end

    test "blocks immutable field changes (module) regardless of proposer" do
      stable = fm([{"id", "actor-x"}, {"module", "Crane.Tools.Old"}])
      branch = fm([{"id", "actor-x"}, {"module", "Crane.Tools.New"}])

      assert {:error, {:immutable_field_changed, fields}} =
               PermissionTable.check_merge(stable, branch, "actor-y", "actor-x")

      assert "module" in fields
    end

    test "allows self-proposed capabilities/tags/votes changes" do
      stable = fm([{"id", "actor-x"}, {"capabilities", "[]"}, {"tags", "[]"}, {"votes", "{}"}])

      branch =
        fm([
          {"id", "actor-x"},
          {"capabilities", "[\"new-cap\"]"},
          {"tags", "[\"new-tag\"]"},
          {"votes", "{\"i1\": 1}"}
        ])

      assert {:ok, :t2} = PermissionTable.check_merge(stable, branch, "actor-x", "actor-x")
    end

    test "status self-demotion (active -> idle) is not self-dealing" do
      stable = fm([{"id", "actor-x"}, {"status", ~s("active")}])
      branch = fm([{"id", "actor-x"}, {"status", ~s("idle")}])

      assert {:ok, _tier} = PermissionTable.check_merge(stable, branch, "actor-x", "actor-x")
    end

    test "status self-activation (offline -> active) IS self-dealing" do
      stable = fm([{"id", "actor-x"}, {"status", ~s("offline")}])
      branch = fm([{"id", "actor-x"}, {"status", ~s("active")}])

      assert {:error, {:self_dealing, fields}} =
               PermissionTable.check_merge(stable, branch, "actor-x", "actor-x")

      assert "status" in fields
    end

    test "external activation (offline -> active) proposed by someone else is fine" do
      stable = fm([{"id", "actor-x"}, {"status", ~s("offline")}])
      branch = fm([{"id", "actor-x"}, {"status", ~s("active")}])

      assert {:ok, _tier} = PermissionTable.check_merge(stable, branch, "actor-y", "actor-x")
    end

    test "no frontmatter changes returns {:ok, :t4}" do
      stable = fm([{"id", "actor-x"}])
      branch = fm([{"id", "actor-x"}])

      assert {:ok, :t4} = PermissionTable.check_merge(stable, branch, "actor-y", "actor-x")
    end

    test "unknown field changes still merge (default allowed) but tier is t2" do
      stable = fm([{"id", "actor-x"}])
      branch = fm([{"id", "actor-x"}, {"totally_new_field", ~s("value")}])

      log =
        capture_log(fn ->
          assert {:ok, :t2} = PermissionTable.check_merge(stable, branch, "actor-x", "actor-x")
        end)

      assert log =~ "unknown frontmatter field"
    end
  end
end
