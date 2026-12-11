# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CallAuditToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Tools.CallAudit

  defp job_for(actor) do
    id = "call-audit-job-#{System.unique_integer([:positive])}"
    ContextBuffer.register_job(id, %{goal: "t", actor_id: actor, channel: "engineer"})
    id
  end

  test "identity is fail-closed: no job, or a job with no actor, signs nothing" do
    assert {:error, :schema, _} = CallAudit.execute(%{"action" => "sign"})
    id = "call-audit-anon-#{System.unique_integer([:positive])}"
    ContextBuffer.register_job(id, %{goal: "t", actor_id: nil, channel: "engineer"})

    assert {:error, :execution, msg} =
             CallAudit.execute(%{"action" => "sign", "__job_id__" => id})

    assert msg =~ "no attributable actor"
  end

  test "a scope too small for its own floor is refused with both numbers; status reports the electorate" do
    plane = "call-tool-plane-#{System.unique_integer([:positive])}"
    {:ok, _} = Crane.Planes.create(%{id: plane, name: "tool plane"})
    actor = "call-tool-actor-#{System.unique_integer([:positive])}"

    :ok =
      EDS.register(actor, %{
        type: "worker",
        capabilities: ["x"],
        agency_level: 1,
        status: "active"
      })

    :ok = Crane.Planes.add_binding(plane, %{"type" => "actor", "ref" => actor})
    on_exit(fn -> EDS.deregister(actor) end)

    job = job_for(actor)

    assert {:error, :execution, msg} =
             CallAudit.execute(%{
               "action" => "sign",
               "scope" => "plane:#{plane}",
               "__job_id__" => job
             })

    assert msg =~ "1 eligible actor(s) but 7 signatures"

    assert {:ok, %{open_call: nil, electorate_size: 1, required: 7}} =
             CallAudit.execute(%{
               "action" => "status",
               "scope" => "plane:#{plane}",
               "__job_id__" => job
             })

    assert {:error, :schema, _} =
             CallAudit.execute(%{"action" => "sign", "scope" => "planet:x", "__job_id__" => job})

    assert {:error, :schema, _} =
             CallAudit.execute(%{"action" => "withdraw", "__job_id__" => job})
  end

  test "the tool declares a trusted reach and is permitted on the operator channel only" do
    assert Crane.Permissions.tier("call_audit") == :trusted
    refute Crane.Permissions.channel_denied?("engineer", "call_audit")

    for channel <- ~w(telegram mcp curiosity_loop) do
      assert Crane.Permissions.channel_denied?(channel, "call_audit"),
             "call_audit must be denied on #{channel}"
    end
  end
end
