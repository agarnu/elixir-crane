# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.OperatorConsole.OutboxTest do
  use ExUnit.Case, async: false

  alias Crane.Channels.Outbox

  setup do
    dir = Path.join(System.tmp_dir!(), "outbox-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{path: Path.join(dir, "operator.json")}
  end

  defp start(path, name, opts \\ []) do
    spec = %{
      id: name,
      start:
        {Outbox, :start_link,
         [Keyword.merge([principal: "operator", name: name, path: path], opts)]},
      restart: :temporary
    }

    start_supervised!(spec)
  end

  test "push, pending, ack: an acked message leaves pending", %{path: path} do
    name = :"outbox_#{System.unique_integer([:positive])}"
    start(path, name)

    :ok = Outbox.push(name, %{text: "first", source: "test"})
    :ok = Outbox.push(name, %{text: "second"})
    [a, b] = Outbox.pending(name)
    assert a.text == "first" and b.text == "second"

    assert :ok = Outbox.ack(name, a.id)
    assert [%{text: "second"}] = Outbox.pending(name)
    assert {:error, :not_found} = Outbox.ack(name, "no-such-id")
    assert Outbox.count(name) == 1
  end

  test "an un-acked message survives a restart; an acked one stays acked", %{path: path} do
    name = :"outbox_#{System.unique_integer([:positive])}"
    pid = start(path, name)

    :ok = Outbox.push(name, %{text: "keep me", context: %{pipeline_id: "pipe-x"}})
    :ok = Outbox.push(name, %{text: "done with"})
    [_, done] = Outbox.pending(name)
    :ok = Outbox.ack(name, done.id)

    stop_supervised!(name)
    refute Process.alive?(pid)
    start(path, name)

    assert [%{text: "keep me", context: %{"pipeline_id" => "pipe-x"}}] = Outbox.pending(name)
    assert length(Outbox.all(name)) == 2
  end

  test "control: without the file, a restart starts empty", %{path: path} do
    name = :"outbox_#{System.unique_integer([:positive])}"
    start(path, name)
    :ok = Outbox.push(name, %{text: "gone"})
    stop_supervised!(name)
    File.rm!(path)
    start(path, name)
    assert Outbox.pending(name) == []
  end

  test "the bound drops the oldest acked first and never an un-acked one", %{path: path} do
    name = :"outbox_#{System.unique_integer([:positive])}"
    start(path, name, max: 3)

    for t <- ~w(a1 a2 u1), do: :ok = Outbox.push(name, %{text: t})
    [a1, a2, _] = Outbox.pending(name)
    :ok = Outbox.ack(name, a1.id)
    :ok = Outbox.ack(name, a2.id)

    :ok = Outbox.push(name, %{text: "u2"})
    assert Enum.map(Outbox.all(name), & &1.text) == ~w(a2 u1 u2)

    :ok = Outbox.push(name, %{text: "u3"})
    :ok = Outbox.push(name, %{text: "u4"})
    assert Enum.map(Outbox.all(name), & &1.text) == ~w(u1 u2 u3 u4)
    assert Outbox.count(name) == 4
  end

  test "an unreadable file is moved aside, not overwritten", %{path: path} do
    File.write!(path, "{not json")
    name = :"outbox_#{System.unique_integer([:positive])}"
    start(path, name)
    assert Outbox.pending(name) == []
    assert [_] = Path.wildcard(path <> ".unreadable-*")
  end

  test "an unknown principal is refused" do
    assert {:error, {:unknown_principal, "nobody"}} = Outbox.push("nobody", %{text: "x"})
  end

  test "clip/2 marks a cut and leaves a short text alone" do
    long = String.duplicate("a", 1_000)
    cut = Outbox.clip(long, 400)
    assert String.length(cut) == 400
    assert String.ends_with?(cut, " [truncated]")
    assert Outbox.clip("short", 400) == "short"
    assert Outbox.clip(String.duplicate("a", 400), 400) == String.duplicate("a", 400)
  end
end
