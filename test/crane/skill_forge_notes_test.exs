# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SkillForgeNotesTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.SkillForge

  setup do
    base = "/tmp/crane-notes-test-#{System.unique_integer([:positive])}"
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

  test "read_notes/1 returns empty string when no notes.md exists yet", %{base: _base} do
    assert SkillForge.read_notes("no-such-actor-yet") == ""
  end

  test "append_note/2 creates notes.md (and the actor directory) on first write", %{base: base} do
    refute File.exists?(Path.join([base, "notes-actor", "notes.md"]))

    assert :ok = SkillForge.append_note("notes-actor", "first observation")

    assert File.exists?(Path.join([base, "notes-actor", "notes.md"]))
    content = SkillForge.read_notes("notes-actor")
    assert content =~ "first observation"
  end

  test "append_note/2 accumulates rather than overwrites", %{base: _base} do
    :ok = SkillForge.append_note("notes-accum", "observation one")
    :ok = SkillForge.append_note("notes-accum", "observation two")

    content = SkillForge.read_notes("notes-accum")
    assert content =~ "observation one"
    assert content =~ "observation two"

    assert content
           |> String.split("observation one")
           |> List.last()
           |> String.contains?("observation two")
  end

  test "notes.md is timestamped per entry", %{base: _base} do
    :ok = SkillForge.append_note("notes-ts", "timed observation")
    content = SkillForge.read_notes("notes-ts")
    assert content =~ ~r/\[\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}/
  end

  test "notes.md coexists with soul.md and is untouched by fork/merge lifecycle", %{base: base} do
    dir = Path.join(base, "notes-and-soul")
    File.mkdir_p!(dir)

    File.write!(Path.join(dir, "soul.md"), """
    ---
    id: notes-and-soul
    type: service
    capabilities: []
    tags: []
    neighborhood: []
    agency_level: 0
    status: active
    version: "1.0"
    stable: true
    votes: {}
    agency_votes: {}
    ---

    Stable guidance body.

    ## Section One

    original content
    """)

    Crane.ExpertiseDirectoryServer.reload_directory()
    on_exit(fn -> :ets.delete(:crane_actor_directory, "notes-and-soul") end)

    :ok = SkillForge.append_note("notes-and-soul", "pre-fork note")

    {:ok, _} = SkillForge.fork("notes-and-soul", "nightly", "forker")

    {:ok, _} =
      SkillForge.patch("notes-and-soul", "nightly", "forker", :replace, %{
        section: "## Section One",
        content: "patched content"
      })

    {:ok, _} = SkillForge.execute_merge("notes-and-soul", "nightly")
    assert SkillForge.read_notes("notes-and-soul") =~ "pre-fork note"
    refute File.exists?(Path.join([dir, "versions", "notes.md"]))
  end
end
