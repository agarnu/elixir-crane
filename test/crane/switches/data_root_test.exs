# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Switches.DataRootTest do
  use ExUnit.Case, async: false

  alias Crane.PersistencePaths

  @runtime Path.expand("../../../config/runtime.exs", __DIR__)

  @path_vars ~w(
    CRANE_DATA_ROOT BLACKBOARD_PATH INITIATIVES_PATH PLANES_PATH PIPELINE_PATH CONTEXT_HISTORY_PATH
    CONVERSATION_HISTORY_PATH ACTOR_NOTEBOOK_PATH ACTOR_BULLETIN_PATH GLOBAL_SOUL_PATH PRIORS_PATH
    PRIORS_EVIDENCE_PATH AUDIT_PATH EVENTLOG_FALLBACK_PATH CONNECTOR_ERROR_LOG_DIR
    CONTEXT_CAPSULE_DIR FIX_MEMORY_DECISION_PATH CHANNEL_INBOX_PATH PHASE_SHADOW_LOG
    CRANE_WRITE_WORKSPACE
  )

  setup do
    saved = Map.new(@path_vars, &{&1, System.get_env(&1)})
    Enum.each(@path_vars, &System.delete_env/1)

    on_exit(fn ->
      Enum.each(saved, fn
        {k, nil} -> System.delete_env(k)
        {k, v} -> System.put_env(k, v)
      end)
    end)

    :ok
  end

  defp prod, do: @runtime |> Config.Reader.read!(env: :prod) |> Keyword.fetch!(:crane)

  defp store_paths(crane) do
    Map.new(PersistencePaths.stores(), fn s -> {s.key, Keyword.get(crane, s.key, s.default)} end)
  end

  test "with no path in the environment every store lives under /data" do
    crane = prod()

    for {key, path} <- store_paths(crane) do
      assert is_binary(path), "#{key} has no default"
      assert String.starts_with?(path, "/data/"), "#{key} defaults to #{path}"
    end

    assert hd(crane[:write_workspace]) == "/data/artifact-features"
  end

  test "CRANE_DATA_ROOT moves every default together" do
    System.put_env("CRANE_DATA_ROOT", "/srv/crane-state")
    crane = prod()

    for {key, path} <- store_paths(crane) do
      assert String.starts_with?(path, "/srv/crane-state/"), "#{key} stayed at #{path}"
    end
  end

  test "an explicit path still wins over the root" do
    System.put_env("PLANES_PATH", "/elsewhere/planes.json")
    assert prod()[:planes_path] == "/elsewhere/planes.json"
  end

  test "a tmpfs mount is not counted as persistent" do
    mountinfo = """
    22 1 0:21 / / ro,relatime - overlay overlay rw
    23 22 0:22 / /tmp rw,nosuid - tmpfs tmpfs rw
    24 22 0:23 / /data rw,relatime - ext4 /dev/sda1 rw
    """

    assert PersistencePaths.parse_mountinfo(mountinfo) == ["/", "/data"]
  end

  test "the boot audit is clean when /data is the one persistent mount" do
    crane = prod()
    keys = Enum.map(PersistencePaths.stores(), & &1.key)
    saved = Map.new(keys, &{&1, Application.fetch_env(:crane, &1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {k, {:ok, v}} -> Application.put_env(:crane, k, v)
        {k, :error} -> Application.delete_env(:crane, k)
      end)
    end)

    Enum.each(store_paths(crane), fn {k, v} -> Application.put_env(:crane, k, v) end)

    summary = PersistencePaths.summary(mountpoints: ["/data"], probe_fn: fn _, _ -> :ok end)
    assert summary.ok
    assert summary.not_persistent == []

    Application.put_env(:crane, :planes_path, "/tmp/planes.json")
    summary = PersistencePaths.summary(mountpoints: ["/data"], probe_fn: fn _, _ -> :ok end)
    refute summary.ok
    assert :planes_path in summary.not_persistent
  end
end
