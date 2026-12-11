# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.AuditTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Audit

  setup do
    tmp_dir =
      Path.join(System.tmp_dir!(), "crane-audit-test-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_dir)
    prev = Application.get_env(:crane, :audit_path)
    Application.put_env(:crane, :audit_path, tmp_dir)

    on_exit(fn ->
      if prev,
        do: Application.put_env(:crane, :audit_path, prev),
        else: Application.delete_env(:crane, :audit_path)

      File.rm_rf!(tmp_dir)
    end)

    {:ok, tmp_dir: tmp_dir}
  end

  test "engineer channel writes to a prefixed filename, not engineer.ndjson", %{tmp_dir: tmp_dir} do
    :ok = Audit.log("engineer", "test_event", %{note: "hello"})

    refute File.exists?(Path.join(tmp_dir, "engineer.ndjson"))
    assert File.exists?(Path.join(tmp_dir, "crane-engineer.ndjson"))

    [line] =
      Path.join(tmp_dir, "crane-engineer.ndjson")
      |> File.read!()
      |> String.split("\n", trim: true)

    decoded = Jason.decode!(line)
    assert decoded["channel"] == "engineer"
    assert decoded["event"] == "test_event"
    assert decoded["note"] == "hello"
  end

  test "other channels are unaffected by the engineer special-case", %{tmp_dir: tmp_dir} do
    :ok = Audit.log("telegram", "test_event", %{})
    :ok = Audit.log("mcp", "test_event", %{})

    assert File.exists?(Path.join(tmp_dir, "telegram.ndjson"))
    assert File.exists?(Path.join(tmp_dir, "mcp.ndjson"))
  end
end
