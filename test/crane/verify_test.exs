# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.VerifyTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.{ExpertiseDirectoryServer, ToolRunner}
  alias Crane.Tools.Verify
  defp sync_directory, do: :sys.get_state(ExpertiseDirectoryServer)

  setup do
    old_process = Application.get_env(:crane, :verify_process_check_fn)
    old_http = Application.get_env(:crane, :verify_http_check_fn)

    on_exit(fn ->
      restore_env(:verify_process_check_fn, old_process)
      restore_env(:verify_http_check_fn, old_http)
    end)

    :ok
  end

  defp restore_env(key, nil), do: Application.delete_env(:crane, key)
  defp restore_env(key, val), do: Application.put_env(:crane, key, val)

  defp unique_id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  test "verify is directory-visible for its capabilities once its real soul.md loads" do
    old_path = Application.get_env(:crane, :actors_path)
    Application.put_env(:crane, :actors_path, Application.app_dir(:crane, "priv/actors"))

    on_exit(fn ->
      if old_path,
        do: Application.put_env(:crane, :actors_path, old_path),
        else: Application.delete_env(:crane, :actors_path)
    end)

    assert {:ok, _count} = ExpertiseDirectoryServer.reload_directory()

    ids = ExpertiseDirectoryServer.who_knows("verification") |> Enum.map(& &1.id)
    assert "verify" in ids
  end

  test "verify resolves to {:direct, actor, module} by exact id" do
    assert {:direct, "verify", Crane.Tools.Verify} = ExpertiseDirectoryServer.dispatch("verify")
  end

  test "verify (name) resolves via resolve_tool_module and list_tools" do
    assert Crane.Tools.Verify = ExpertiseDirectoryServer.resolve_tool_module("verify")
    assert "verify" in ExpertiseDirectoryServer.list_tools()
  end

  test "describe_all_tools includes verify's catalog entry" do
    names = ExpertiseDirectoryServer.describe_all_tools() |> Enum.map(& &1.name)
    assert "verify" in names
  end

  test "missing check/actor_id/domain is a schema error" do
    assert {:error, :schema, _} = Verify.execute(%{})
    assert {:error, :schema, _} = Verify.execute(%{"check" => "file_exists"})
  end

  test "blank actor_id/domain is a schema error" do
    assert {:error, :schema, _} =
             Verify.execute(%{
               "check" => "file_exists",
               "actor_id" => " ",
               "domain" => "x",
               "path" => "/tmp"
             })
  end

  test "unknown check name is a schema error" do
    assert {:error, :schema, msg} =
             Verify.execute(%{"check" => "nope", "actor_id" => "a", "domain" => "d"})

    assert msg =~ "unknown check"
  end

  describe "check=file_exists" do
    test "an existing path passes and records :success" do
      actor_id = unique_id("verify-actor")

      path =
        System.tmp_dir!() |> Path.join("verify-test-exists-#{System.unique_integer([:positive])}")

      File.write!(path, "x")
      on_exit(fn -> File.rm(path) end)

      assert {:ok, %{passed: true, detail: %{path: ^path}}} =
               Verify.execute(%{
                 "check" => "file_exists",
                 "actor_id" => actor_id,
                 "domain" => "fs",
                 "path" => path
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "fs") > 0.5
    end

    test "a missing path fails and records :failure" do
      actor_id = unique_id("verify-actor")
      path = "/no/such/path/#{System.unique_integer([:positive])}"

      assert {:ok, %{passed: false}} =
               Verify.execute(%{
                 "check" => "file_exists",
                 "actor_id" => actor_id,
                 "domain" => "fs",
                 "path" => path
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "fs") < 0.5
    end

    test "missing path param is a schema error" do
      assert {:error, :schema, _} =
               Verify.execute(%{"check" => "file_exists", "actor_id" => "a", "domain" => "d"})
    end
  end

  describe "check=process_running" do
    test "a running process passes and records :success" do
      Application.put_env(:crane, :verify_process_check_fn, fn "beam" -> {:ok, true} end)
      actor_id = unique_id("verify-actor")

      assert {:ok, %{passed: true, detail: %{name: "beam"}}} =
               Verify.execute(%{
                 "check" => "process_running",
                 "actor_id" => actor_id,
                 "domain" => "proc",
                 "name" => "beam"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "proc") > 0.5
    end

    test "a not-running process fails and records :failure" do
      Application.put_env(:crane, :verify_process_check_fn, fn "ghost" -> {:ok, false} end)
      actor_id = unique_id("verify-actor")

      assert {:ok, %{passed: false}} =
               Verify.execute(%{
                 "check" => "process_running",
                 "actor_id" => actor_id,
                 "domain" => "proc",
                 "name" => "ghost"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "proc") < 0.5
    end

    test "the check function failing (e.g. pgrep missing) is a classified execution error, no outcome recorded" do
      Application.put_env(:crane, :verify_process_check_fn, fn _name -> {:error, "enoent"} end)
      actor_id = unique_id("verify-actor")

      assert {:error, :execution, _} =
               Verify.execute(%{
                 "check" => "process_running",
                 "actor_id" => actor_id,
                 "domain" => "proc",
                 "name" => "x"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "proc") == 0.5
    end

    test "missing name param is a schema error" do
      assert {:error, :schema, _} =
               Verify.execute(%{"check" => "process_running", "actor_id" => "a", "domain" => "d"})
    end
  end

  describe "check=http_ok" do
    test "a 2xx response passes and records :success" do
      Application.put_env(:crane, :verify_http_check_fn, fn "http://ok", _timeout ->
        {:ok, 204}
      end)

      actor_id = unique_id("verify-actor")

      assert {:ok, %{passed: true, detail: %{status: 204}}} =
               Verify.execute(%{
                 "check" => "http_ok",
                 "actor_id" => actor_id,
                 "domain" => "net",
                 "url" => "http://ok"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "net") > 0.5
    end

    test "a non-2xx response fails and records :failure" do
      Application.put_env(:crane, :verify_http_check_fn, fn "http://bad", _timeout ->
        {:ok, 500}
      end)

      actor_id = unique_id("verify-actor")

      assert {:ok, %{passed: false, detail: %{status: 500}}} =
               Verify.execute(%{
                 "check" => "http_ok",
                 "actor_id" => actor_id,
                 "domain" => "net",
                 "url" => "http://bad"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "net") < 0.5
    end

    test "a connection failure is treated as a failed (not errored) check" do
      Application.put_env(:crane, :verify_http_check_fn, fn "http://down", _timeout ->
        {:error, :econnrefused}
      end)

      actor_id = unique_id("verify-actor")

      assert {:ok, %{passed: false, detail: %{error: _}}} =
               Verify.execute(%{
                 "check" => "http_ok",
                 "actor_id" => actor_id,
                 "domain" => "net",
                 "url" => "http://down"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "net") < 0.5
    end

    test "missing url param is a schema error" do
      assert {:error, :schema, _} =
               Verify.execute(%{"check" => "http_ok", "actor_id" => "a", "domain" => "d"})
    end
  end

  describe "check=shell_exit_0" do
    test "a zero-exit command passes and records :success" do
      actor_id = unique_id("verify-actor")

      assert {:ok, %{passed: true}} =
               Verify.execute(%{
                 "check" => "shell_exit_0",
                 "actor_id" => actor_id,
                 "domain" => "sh",
                 "command" => "true"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "sh") > 0.5
    end

    test "a non-zero-exit command fails and records :failure" do
      actor_id = unique_id("verify-actor")

      assert {:ok, %{passed: false}} =
               Verify.execute(%{
                 "check" => "shell_exit_0",
                 "actor_id" => actor_id,
                 "domain" => "sh",
                 "command" => "false"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "sh") < 0.5
    end

    test "a command blocked by ShellExec's own security policy is a schema error, no outcome recorded" do
      actor_id = unique_id("verify-actor")

      assert {:error, :schema, _} =
               Verify.execute(%{
                 "check" => "shell_exit_0",
                 "actor_id" => actor_id,
                 "domain" => "sh",
                 "command" => "sudo rm -rf /"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "sh") == 0.5
    end

    test "missing command param is a schema error" do
      assert {:error, :schema, _} =
               Verify.execute(%{"check" => "shell_exit_0", "actor_id" => "a", "domain" => "d"})
    end
  end

  describe "check=still_fresh" do
    test "a recent verified_at within max_age_seconds passes and records :success" do
      actor_id = unique_id("verify-actor")
      verified_at = DateTime.utc_now() |> DateTime.to_iso8601()

      assert {:ok, %{passed: true, detail: %{age_seconds: age}}} =
               Verify.execute(%{
                 "check" => "still_fresh",
                 "actor_id" => actor_id,
                 "domain" => "freshness",
                 "verified_at" => verified_at,
                 "max_age_seconds" => 60
               })

      assert age >= 0 and age <= 5

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "freshness") > 0.5
    end

    test "a verified_at older than max_age_seconds fails and records :failure" do
      actor_id = unique_id("verify-actor")
      stale_at = DateTime.utc_now() |> DateTime.add(-3_600, :second) |> DateTime.to_iso8601()

      assert {:ok, %{passed: false}} =
               Verify.execute(%{
                 "check" => "still_fresh",
                 "actor_id" => actor_id,
                 "domain" => "freshness",
                 "verified_at" => stale_at,
                 "max_age_seconds" => 60
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "freshness") < 0.5
    end

    test "an invalid verified_at is a schema error, no outcome recorded" do
      actor_id = unique_id("verify-actor")

      assert {:error, :schema, _} =
               Verify.execute(%{
                 "check" => "still_fresh",
                 "actor_id" => actor_id,
                 "domain" => "freshness",
                 "verified_at" => "not-a-timestamp"
               })

      sync_directory()
      assert ExpertiseDirectoryServer.get_credibility(actor_id, "freshness") == 0.5
    end

    test "missing verified_at param is a schema error" do
      assert {:error, :schema, _} =
               Verify.execute(%{"check" => "still_fresh", "actor_id" => "a", "domain" => "d"})
    end
  end

  test "ToolRunner dispatch reaches Verify and records the outcome" do
    actor_id = unique_id("verify-actor")

    assert {:ok, %{passed: true}} =
             ToolRunner.call(unique_id("job"), "verify", %{
               "check" => "file_exists",
               "actor_id" => actor_id,
               "domain" => "fs",
               "path" => "/"
             })

    sync_directory()
    assert ExpertiseDirectoryServer.get_credibility(actor_id, "fs") > 0.5
  end
end
