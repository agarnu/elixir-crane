# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DataStore.RehydratorBootRaceTest do
  @moduledoc false
  use ExUnit.Case, async: false
  @moduletag :db

  alias Crane.DataStore
  alias Crane.DataStore.{Rehydrator, Server}
  alias Crane.ExpertiseDirectoryServer, as: EDS

  @by "rehydrator-race-test"

  setup do
    assert DataStore.available?(),
           "Crane.DataRepo must be running (CRANE_DB_TESTS=1 + DATABASE_URL)"

    on_exit(fn -> :sys.replace_state(EDS, &Map.merge(&1, %{loaded: true, load_waiters: []})) end)
    :ok
  end

  test "a store whose soul the disk scan has not reached yet is started once the scan runs" do
    id = "race-#{System.unique_integer([:positive])}"

    assert {:ok, _} =
             DataStore.create(
               id,
               %{"description" => "Boot race probe.", "capabilities" => ["#{id}-probe"]},
               @by
             )

    on_exit(fn -> DataStore.drop(id, @by) end)
    :ok = DataStore.stop_server(id)
    :ets.delete(:crane_actor_directory, id)
    :sys.replace_state(EDS, &Map.merge(&1, %{loaded: false, load_waiters: []}))

    assert unregistered?(id, 50), "store #{id} still registered after stop_server"
    refute id in Enum.map(DataStore.store_souls(), &elem(&1, 0))
    assert File.exists?(Path.join([EDS.actors_root(), id, "soul.md"]))
    rehydrator = Task.async(fn -> Rehydrator.start_link() end)
    early = Task.yield(rehydrator, 300)

    send(EDS, :load_from_disk)

    assert {:ok, :ignore} = early || Task.yield(rehydrator, 10_000)

    assert Server.whereis(id) != nil,
           "store #{id} was on disk at boot but its process was not started"

    assert early == nil, "the Rehydrator returned before the directory's disk scan ran"
    assert {:ok, _} = DataStore.describe(id)
  end

  defp unregistered?(id, tries) do
    cond do
      Server.whereis(id) == nil ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(10)
        unregistered?(id, tries - 1)
    end
  end
end
