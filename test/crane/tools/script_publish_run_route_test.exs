# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ScriptPublishRunRouteTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.{ContextBuffer, Scripts}
  alias Crane.Tools.ScriptPublish

  @env_keys [:write_workspace, :scripts_root, :codeact_allowed_actors]
  @first_clause ~s(script_publish: an authority admission is not honoured over channel "engineer"; petition for a mandate)

  setup do
    saved = for k <- @env_keys, do: {k, Application.fetch_env(:crane, k)}

    base = Path.join(System.tmp_dir!(), "sp-route-#{System.unique_integer([:positive])}")
    ws = Path.join(base, "ws")
    store = Path.join(base, "store")
    File.mkdir_p!(ws)
    File.mkdir_p!(store)
    Application.put_env(:crane, :write_workspace, [ws])
    Application.put_env(:crane, :scripts_root, store)

    on_exit(fn ->
      for {k, old} <- saved do
        case old do
          {:ok, v} -> Application.put_env(:crane, k, v)
          :error -> Application.delete_env(:crane, k)
        end
      end

      File.rm_rf(base)
    end)

    :ok
  end

  defp job(actor, channel) do
    id = "job-sp-route-#{System.unique_integer([:positive])}"

    ContextBuffer.register_job(id, %{
      goal: "script_publish run route",
      channel: channel,
      actor_id: actor
    })

    on_exit(fn -> ContextBuffer.clear(id) end)
    id
  end

  defp draft!(owner, name) do
    dir = Scripts.drafts_dir(owner)
    File.mkdir_p!(dir)
    path = Path.join(dir, "#{name}.py")
    File.write!(path, "print('route #{name}')\n")
    path
  end

  defp publish(owner, channel, name) do
    path = draft!(owner, name)

    {path,
     ScriptPublish.execute(%{"name" => name, "path" => path, "__job_id__" => job(owner, channel)})}
  end

  test "engineer on engineer, code_act kept to code-runner: the refusal names the delegate route and the draft's path" do
    Application.put_env(:crane, :codeact_allowed_actors, ["code-runner"])

    {path, result} = publish("engineer", "engineer", "route-#{System.unique_integer([:positive])}")
    assert {:error, :schema, msg} = result
    assert String.starts_with?(msg, @first_clause)
    assert msg =~ ~s(delegate with actor_id "code-runner")
    assert msg =~ path

    assert msg ==
             @first_clause <>
               ~s(. If you were publishing the draft in order to run it, that needs no publication: delegate with actor_id "code-runner", give it the path #{path}, and ask it to read the file and run its content with code_act.)
  end

  test "control: when engineer may call code_act itself, the refusal is exactly today's" do
    for allowed <- [:all, ["engineer", "code-runner"]] do
      Application.put_env(:crane, :codeact_allowed_actors, allowed)
      {_path, result} = publish("engineer", "engineer", "ctl-#{System.unique_integer([:positive])}")
      assert {:error, :schema, msg} = result
      assert msg == @first_clause, "allowed=#{inspect(allowed)}: #{msg}"
    end
  end

  test "control: no actor enabled for code_act, so no route and the refusal is exactly today's" do
    Application.put_env(:crane, :codeact_allowed_actors, [])
    {_path, result} = publish("engineer", "engineer", "none-#{System.unique_integer([:positive])}")
    assert {:error, :schema, msg} = result
    assert msg == @first_clause
  end

  test "control: the :not_admitted refusal is unchanged and carries no route sentence" do
    Application.put_env(:crane, :codeact_allowed_actors, ["code-runner"])
    owner = "sp-route-#{System.unique_integer([:positive])}"
    name = "na-#{System.unique_integer([:positive])}"
    {path, result} = publish(owner, "engineer", name)
    sha = Scripts.sha256(File.read!(path))

    assert {:error, :schema, msg} = result
    assert msg =~ "script_publish needs a mandate: "

    assert String.ends_with?(
             msg,
             ~s(Petition for action 'script_publish' with instance ) <>
               Jason.encode!(%{"name" => name, "sha256" => sha}) <>
               " (two peer sign-offs), claim it, then call again."
           )

    refute msg =~ "delegate with actor_id"
  end
end
