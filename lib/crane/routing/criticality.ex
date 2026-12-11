# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Routing.Criticality do
  @moduledoc """
  Decides when work is routed to a stronger profile and which models are excluded from
  escalation drafting. A purpose or job becomes critical from configured purposes and tool
  names. Once a critical tool call is seen, the job stays on that profile for the process and
  a routing event is appended to its event log. Drafting exclusions come from configured
  drafting purposes and tools, the registry's coding-unsuited models, and recent job events
  such as length-truncated model calls.
  - enabled?/0, purposes/0 and tools/0 read the criticality configuration keys.
  - purpose_profile/2 and job_profile/3 resolve the stronger profile or nil.
  - first_critical_call/1 finds the first critical tool call in a turn list.
  - escalation_exclusions/2 returns excluded models and the reason.
  - drafting_evidence/1 inspects job events for drafting tool calls or truncated calls.
  """

  alias Crane.EventLog

  @default_purposes [:code_act, :evaluate]
  @default_tools ~w(code_act file_write patch_skill spawn_actor call_audit)
  @profile :stronger
  @default_drafting_purposes [:code_act]
  @default_drafting_tools ~w(code_act file_write patch_skill spawn_actor)
  @default_drafting_exclude []
  @job_window 2_000

  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:crane, :criticality_routing, :on) != :off

  @spec purposes() :: [atom()]
  def purposes, do: Application.get_env(:crane, :critical_purposes, @default_purposes)

  @spec tools() :: [String.t()]
  def tools, do: Application.get_env(:crane, :critical_tools, @default_tools)

  @spec purpose_profile(atom() | nil, atom() | nil) :: atom() | nil
  def purpose_profile(purpose, explicit \\ nil)
  def purpose_profile(_purpose, explicit) when not is_nil(explicit), do: explicit

  def purpose_profile(purpose, nil) do
    if enabled?() and purpose in purposes(), do: @profile, else: nil
  end

  @spec job_profile(String.t() | nil, atom() | nil, [map()]) :: atom() | nil
  def job_profile(job_id, explicit, turns \\ [])
  def job_profile(_job_id, explicit, _turns) when not is_nil(explicit), do: explicit

  def job_profile(job_id, nil, turns) do
    cond do
      not enabled?() -> nil
      sticky?(job_id) -> @profile
      hit = first_critical_call(turns) -> mark(job_id, hit)
      true -> nil
    end
  end

  @doc false
  def sticky?(job_id) when is_binary(job_id), do: Process.get({__MODULE__, job_id}) == true
  def sticky?(_), do: false

  @doc false
  def first_critical_call(turns) when is_list(turns) do
    critical = tools()

    Enum.find_value(turns, fn
      %{role: "tool_call", meta: meta} when is_map(meta) ->
        tool = meta[:tool_name] || meta["tool_name"]
        if is_binary(tool) and tool in critical, do: {tool, meta[:step] || meta["step"]}

      _ ->
        nil
    end)
  end

  def first_critical_call(_), do: nil

  @spec drafting_purposes() :: [atom()]
  def drafting_purposes,
    do: Application.get_env(:crane, :drafting_purposes, @default_drafting_purposes)

  @spec drafting_tools() :: [String.t()]
  def drafting_tools, do: Application.get_env(:crane, :drafting_tools, @default_drafting_tools)

  @spec drafting_exclude() :: [String.t()]
  def drafting_exclude do
    configured =
      Application.get_env(:crane, :escalation_drafting_exclude, @default_drafting_exclude)

    Enum.uniq(configured ++ Crane.Vendor.ModelRegistry.coding_unsuited())
  end

  @spec drafting_purpose?(atom() | nil) :: boolean()
  def drafting_purpose?(purpose), do: purpose in drafting_purposes()

  @spec escalation_exclusions(String.t() | nil, boolean()) :: {[String.t()], term()}
  def escalation_exclusions(job_id, purpose_hint \\ false) do
    cond do
      not enabled?() -> {[], nil}
      drafting_exclude() == [] -> {[], nil}
      purpose_hint -> {drafting_exclude(), :drafting_purpose}
      why = drafting_evidence(job_events(job_id)) -> {drafting_exclude(), why}
      true -> {[], nil}
    end
  end

  @doc false
  def drafting_evidence(events) when is_list(events) do
    tools = drafting_tools()
    excluded = drafting_exclude()

    Enum.find_value(events, fn
      %{type: "tool_call", payload: p} when is_map(p) ->
        tool = p["tool"] || p[:tool]
        if is_binary(tool) and tool in tools, do: {:drafting_tool, tool}

      %{type: "vendor_llm_call", payload: p} when is_map(p) ->
        model = p["model"] || p[:model]

        if (p["finish_reason"] || p[:finish_reason]) == "length" and model in excluded,
          do: {:ceiling_cut, model}

      _ ->
        nil
    end)
  end

  def drafting_evidence(_), do: nil

  defp job_events(job_id) when is_binary(job_id) do
    EventLog.recent("job:#{job_id}", @job_window)
  rescue
    e ->
      Crane.FailSoft.record("criticality.job_events", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("criticality.job_events", {:exit, reason})
      []
  end

  defp job_events(_), do: []

  defp mark(job_id, {tool, step}) do
    if is_binary(job_id) do
      Process.put({__MODULE__, job_id}, true)

      try do
        EventLog.append("job:#{job_id}", "routing_criticality", %{
          profile: @profile,
          tool: tool,
          step: step,
          source: :critical_tool
        })
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    @profile
  end
end
