# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace.FrameGrants do
  @moduledoc """
  This module computes which tools an actor is granted during a trace frame job on the
  activation channel. A job counts as a frame job only when it has no parent or fork origin
  and carries non-empty trace activation metadata; otherwise no grants are returned. Grants
  come from active privileges held by the actor whose ids use the frame prefix, excluding
  wildcard privileges, privileges that do not apply to the channel, actions held by channel
  policy, and actions currently switched off. Any lookup error or exit is recorded and yields
  an empty set, so the default is no access.
  - tools_for/3 returns the MapSet of granted tool actions for an actor, channel, and job id.
  - frame_job?/1 reports whether a job id belongs to a top-level frame job.
  """

  alias Crane.Mandate.{Privilege, PrivilegeRegistry}
  alias Crane.Permissions.ChannelPolicy

  @channels ["activation"]

  @spec tools_for(String.t() | nil, String.t() | nil, String.t() | nil) :: MapSet.t()
  def tools_for(actor, channel, job_id \\ nil)

  def tools_for(actor, channel, job_id) when is_binary(actor) and channel in @channels do
    if frame_job?(job_id), do: granted(actor, channel), else: MapSet.new()
  end

  def tools_for(_actor, _channel, _job_id), do: MapSet.new()

  @spec frame_job?(String.t() | nil) :: boolean()
  def frame_job?(job_id) when is_binary(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{} = m ->
        is_nil(m[:parent_job]) and is_nil(m[:fork_of]) and is_map(m[:trace_activation]) and
          m[:trace_activation] != %{}

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def frame_job?(_), do: false

  defp granted(actor, channel) do
    PrivilegeRegistry.list(holder: actor, status: :active)
    |> Enum.filter(fn p ->
      String.starts_with?(p.id, "prv-frame-") and not Privilege.wildcard?(p) and
        Privilege.applies_on?(p, channel) and not ChannelPolicy.held?(p.action) and
        not switched_off?(p.action)
    end)
    |> MapSet.new(& &1.action)
  rescue
    e ->
      Crane.FailSoft.record("trace_frame_grants.tools_for", e)
      MapSet.new()
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_frame_grants.tools_for", {:exit, reason})
      MapSet.new()
  end

  defp switched_off?(tool) do
    case Crane.Permissions.manifest_for(tool) do
      {:ok, m} -> Crane.Permissions.Switches.blocking(m.reach, nil, tool: tool) != nil
      _ -> true
    end
  end
end
