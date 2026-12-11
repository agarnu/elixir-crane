# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ForkDepthGraceTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.Jobs.LlmReact

  defp fork_payload(depth) do
    %{
      phase_fork_meta: %{scope: "s", reason: :merge_window_missed, record_id: "wip-0-x"},
      delegation_depth: depth
    }
  end

  test "a fork's carried depth governs during the grace window and resets to 0 after it" do
    job_id = "grace-#{System.unique_integer([:positive])}"
    ContextBuffer.register_job(job_id, %{goal: "g", delegation_depth: 2})
    assert %{delegation_depth: 2} = LlmReact.expire_fork_depth_grace(job_id, fork_payload(2), 1)
    assert %{delegation_depth: 2} = LlmReact.expire_fork_depth_grace(job_id, fork_payload(2), 2)
    assert ContextBuffer.get_job_meta(job_id)[:delegation_depth] == 2
    assert %{delegation_depth: 0} = LlmReact.expire_fork_depth_grace(job_id, fork_payload(2), 3)
    assert ContextBuffer.get_job_meta(job_id)[:delegation_depth] == 0
  end

  test "an ordinary delegate sub-job (no fork meta) never resets — real depth keeps decaying" do
    job_id = "no-grace-#{System.unique_integer([:positive])}"
    ContextBuffer.register_job(job_id, %{goal: "g", delegation_depth: 2})

    payload = %{phase_fork_meta: nil, delegation_depth: 2}
    assert %{delegation_depth: 2} = LlmReact.expire_fork_depth_grace(job_id, payload, 9)
    assert ContextBuffer.get_job_meta(job_id)[:delegation_depth] == 2
  end

  test "a fork that carried depth 0 (root origin) is untouched at every step" do
    job_id = "zero-grace-#{System.unique_integer([:positive])}"
    assert %{delegation_depth: 0} = LlmReact.expire_fork_depth_grace(job_id, fork_payload(0), 5)
  end
end
