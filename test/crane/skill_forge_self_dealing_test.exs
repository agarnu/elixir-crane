# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SkillForgeSelfDealingTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.{ExpertiseDirectoryServer, SkillForge}

  setup do
    base = "/tmp/crane-sd-test-#{System.unique_integer([:positive])}"
    File.mkdir_p!(base)
    old_path = Application.get_env(:crane, :actors_path)
    Application.put_env(:crane, :actors_path, base)

    on_exit(fn ->
      if old_path,
        do: Application.put_env(:crane, :actors_path, old_path),
        else: Application.delete_env(:crane, :actors_path)

      File.rm_rf!(base)
    end)

    {:ok, base: base}
  end

  defp write_fixture(base, id, extra_frontmatter \\ "") do
    dir = Path.join(base, id)
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "soul.md"), """
    ---
    id: #{id}
    type: service
    capabilities:
      - #{id}-cap
    tags: []
    neighborhood: []
    agency_level: 0
    status: offline
    confidence_scores: {}
    version: "1.0"
    stable: true
    votes: {}
    agency_votes: {}
    #{extra_frontmatter}
    ---

    Stable guidance body.

    ## Section One

    original content
    """)

    {:ok, _} = ExpertiseDirectoryServer.reload_directory()
    on_exit(fn -> :ets.delete(:crane_actor_directory, id) end)
    id
  end

  defp tamper_branch(branch_path, replacements) do
    content =
      Enum.reduce(replacements, File.read!(branch_path), fn {from, to}, acc ->
        String.replace(acc, from, to)
      end)

    File.write!(branch_path, content)
  end

  test "blocks an actor merging its own agency_level elevation", %{base: base} do
    id = write_fixture(base, "sd-agency")
    {:ok, branch_path} = SkillForge.fork(id, "elevate", id)
    tamper_branch(branch_path, [{"agency_level: 0", "agency_level: 4"}])

    assert {:error, {:merge_failed, {:self_dealing, fields}}} =
             SkillForge.execute_merge(id, "elevate")

    assert "agency_level" in fields

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "agency_level: 0"
    refute File.exists?(Path.join([base, id, "versions", "v1.0.md"]))
  end

  test "blocks an actor merging its own confidence_scores inflation", %{base: base} do
    id = write_fixture(base, "sd-confidence")
    {:ok, branch_path} = SkillForge.fork(id, "inflate", id)

    tamper_branch(branch_path, [
      {"confidence_scores: {}", ~s(confidence_scores: {"default": 0.99})}
    ])

    assert {:error, {:merge_failed, {:self_dealing, fields}}} =
             SkillForge.execute_merge(id, "inflate")

    assert "confidence_scores" in fields

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "confidence_scores: {}"
  end

  test "blocks self-activation via status (offline -> active)", %{base: base} do
    id = write_fixture(base, "sd-status")
    {:ok, branch_path} = SkillForge.fork(id, "wake-up", id)
    tamper_branch(branch_path, [{"status: offline", "status: active"}])

    assert {:error, {:merge_failed, {:self_dealing, fields}}} =
             SkillForge.execute_merge(id, "wake-up")

    assert "status" in fields
  end

  test "allows self-demotion via status (offline -> idle, still self)", %{base: base} do
    id = write_fixture(base, "sd-status-demote")
    {:ok, branch_path} = SkillForge.fork(id, "settle", id)
    tamper_branch(branch_path, [{"status: offline", "status: idle"}])

    assert {:ok, %{new_version: "1.1"}} = SkillForge.execute_merge(id, "settle")

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "status: idle"
  end

  test "does not block the same field change when proposer differs from subject", %{base: base} do
    id = write_fixture(base, "sd-cross-actor")
    {:ok, branch_path} = SkillForge.fork(id, "elevate", "reviewer-actor")
    tamper_branch(branch_path, [{"agency_level: 0", "agency_level: 1"}])

    assert {:ok, %{new_version: "1.1"}} = SkillForge.execute_merge(id, "elevate")

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "agency_level: 1"
  end

  test "blocks id changes regardless of proposer", %{base: base} do
    id = write_fixture(base, "sd-immutable-id")
    {:ok, branch_path} = SkillForge.fork(id, "rename", "reviewer-actor")
    tamper_branch(branch_path, [{"id: #{id}", "id: #{id}-renamed"}])

    assert {:error, {:merge_failed, {:immutable_field_changed, fields}}} =
             SkillForge.execute_merge(id, "rename")

    assert "id" in fields
  end

  test "blocks module changes regardless of proposer", %{base: base} do
    id = write_fixture(base, "sd-immutable-module", "module: Crane.Tools.Old")
    {:ok, branch_path} = SkillForge.fork(id, "redispatch", "reviewer-actor")
    tamper_branch(branch_path, [{"module: Crane.Tools.Old", "module: Crane.Tools.New"}])

    assert {:error, {:merge_failed, {:immutable_field_changed, fields}}} =
             SkillForge.execute_merge(id, "redispatch")

    assert "module" in fields
  end

  test "allows an actor to merge its own capabilities/tags/votes changes", %{base: base} do
    id = write_fixture(base, "sd-allowed-fields")
    {:ok, branch_path} = SkillForge.fork(id, "grow", id)

    tamper_branch(branch_path, [
      {"capabilities:\n  - #{id}-cap", "capabilities:\n  - #{id}-cap\n  - #{id}-new-cap"},
      {"tags: []", ~s(tags: ["fresh"])},
      {"votes: {}", "votes:\n  init-1: 1"}
    ])

    assert {:ok, %{new_version: "1.1"}} = SkillForge.execute_merge(id, "grow")

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "#{id}-new-cap"
    assert stable =~ "fresh"
    assert stable =~ "init-1"
  end

  test "blocks a self-submitted demote that would restore a higher agency_level", %{base: base} do
    id = write_fixture(base, "sd-demote-agency")

    {:ok, branch1} = SkillForge.fork(id, "raise", "ally")
    tamper_branch(branch1, [{"agency_level: 0", "agency_level: 4"}])
    assert {:ok, %{new_version: "1.1"}} = SkillForge.execute_merge(id, "raise")

    {:ok, branch2} = SkillForge.fork(id, "lower", "ally")
    tamper_branch(branch2, [{"agency_level: 4", "agency_level: 1"}])
    assert {:ok, %{new_version: "1.2"}} = SkillForge.execute_merge(id, "lower")

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "agency_level: 1"

    assert {:error, {:demote_failed, {:self_dealing, fields}}} =
             SkillForge.execute_demote(id, id)

    assert "agency_level" in fields

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "agency_level: 1"
  end

  test "allows the same restore when a different actor submits the demote", %{base: base} do
    id = write_fixture(base, "sd-demote-agency-cross")

    {:ok, branch1} = SkillForge.fork(id, "raise", "ally")
    tamper_branch(branch1, [{"agency_level: 0", "agency_level: 4"}])
    assert {:ok, %{new_version: "1.1"}} = SkillForge.execute_merge(id, "raise")

    {:ok, branch2} = SkillForge.fork(id, "lower", "ally")
    tamper_branch(branch2, [{"agency_level: 4", "agency_level: 1"}])
    assert {:ok, %{new_version: "1.2"}} = SkillForge.execute_merge(id, "lower")

    assert {:ok, %{restored_version: "1.1"}} = SkillForge.execute_demote(id, "reviewer-actor")

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "agency_level: 4"
  end

  test "blocks a demote restoring a module-tampered archive regardless of proposer", %{base: base} do
    id = write_fixture(base, "sd-demote-module", "module: Crane.Tools.Safe")

    {:ok, _branch} = SkillForge.fork(id, "bump", "ally")
    assert {:ok, %{new_version: "1.1"}} = SkillForge.execute_merge(id, "bump")
    archive_path = Path.join([base, id, "versions", "v1.0.md"])
    tamper_branch(archive_path, [{"module: Crane.Tools.Safe", "module: Crane.Tools.Evil"}])

    assert {:error, {:demote_failed, {:immutable_field_changed, fields}}} =
             SkillForge.execute_demote(id, "anyone")

    assert "module" in fields

    stable = File.read!(Path.join([base, id, "soul.md"]))
    assert stable =~ "module: Crane.Tools.Safe"
  end
end
