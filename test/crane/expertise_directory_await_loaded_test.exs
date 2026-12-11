# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ExpertiseDirectoryAwaitLoadedTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS

  setup do
    on_exit(fn -> :sys.replace_state(EDS, &Map.merge(&1, %{loaded: true, load_waiters: []})) end)
    :ok
  end

  test "the running server has finished its boot scan" do
    assert EDS.await_loaded(1_000) == :ok
  end

  test "a caller that arrives before the disk scan waits for it, and then sees the souls it loaded" do
    id = "await-loaded-#{System.unique_integer([:positive])}"
    dir = Path.join(EDS.actors_root(), id)
    File.mkdir_p!(dir)

    File.write!(
      Path.join(dir, "soul.md"),
      "---\nid: #{id}\ntype: store\nstatus: active\n---\n\nawait_loaded probe\n"
    )

    on_exit(fn ->
      File.rm_rf(dir)
      :ets.delete(:crane_actor_directory, id)
    end)

    :sys.replace_state(EDS, &Map.merge(&1, %{loaded: false, load_waiters: []}))
    assert EDS.get_soul(id) == nil

    waiter = Task.async(fn -> {EDS.await_loaded(5_000), EDS.get_soul(id)} end)

    assert Task.yield(waiter, 200) == nil, "await_loaded returned before the disk scan ran"
    assert [_] = :sys.get_state(EDS).load_waiters

    send(EDS, :load_from_disk)

    assert {:ok, {:ok, soul}} = Task.yield(waiter, 5_000)
    assert soul != nil, "await_loaded returned :ok but the scanned soul is not in the directory"
    assert to_string(soul.type) == "store"
    assert %{loaded: true, load_waiters: []} = :sys.get_state(EDS)
  end

  test "a timeout is an {:error, _} the caller can degrade on, never a raise or a hang" do
    :sys.replace_state(EDS, &Map.merge(&1, %{loaded: false, load_waiters: []}))

    assert {:error, :timeout} = EDS.await_loaded(50)
    assert Process.alive?(Process.whereis(EDS))
  end
end
