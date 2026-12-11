# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tool.ActorGate do
  @moduledoc """
  Decides which gated tools (decide_task and code_act) an actor may call, and builds the
  refusal, routing, and hint information that describes those limits. It answers whether a
  given actor is enabled for a gated tool, using the actor list from
  DecideTask.allowed_actors/0 and the :codeact_allowed_actors application setting. It also
  produces the catalog block and hint text for calls that are kept to another actor, and
  routes/2 omits tools whose channel is denied by Crane.Permissions. Failures during route
  lookup are recorded through Crane.FailSoft and produce no routes.
  - gated_tools/0: the tool names subject to actor gating.
  - refusal/2: nil when the actor is allowed, otherwise a map with the tool, actor, and
    enabled actors.
  - routes/2: gated tools enabled for an actor on a channel that is not denied.
  - catalog_block/1: text listing tools kept to other actors.
  - hint/2: a sentence explaining why a tool is refused for the current actor.
  """

  @gated_tools ~w(decide_task code_act)

  @spec gated_tools() :: [String.t()]
  def gated_tools, do: @gated_tools

  @spec refusal(String.t(), String.t() | nil) ::
          nil | %{tool: String.t(), actor: String.t() | nil, enabled: [String.t()]}
  def refusal("decide_task", actor) do
    allowed = Crane.Tools.DecideTask.allowed_actors()

    if is_binary(actor) and actor in allowed,
      do: nil,
      else: %{tool: "decide_task", actor: actor, enabled: allowed}
  end

  def refusal("code_act", actor) do
    case Application.get_env(:crane, :codeact_allowed_actors, []) do
      :all ->
        nil

      allowed when is_list(allowed) ->
        if is_binary(actor) and actor in allowed,
          do: nil,
          else: %{tool: "code_act", actor: actor, enabled: allowed}

      _ ->
        %{tool: "code_act", actor: actor, enabled: []}
    end
  end

  def refusal(_tool, _actor), do: nil

  @spec routes(String.t() | nil, String.t() | nil) :: [%{tool: String.t(), enabled: [String.t()]}]
  def routes(actor_id, channel) when is_binary(channel) do
    for tool <- @gated_tools,
        %{enabled: [_ | _] = enabled} <- [refusal(tool, actor_id)],
        not Crane.Permissions.channel_denied?(channel, tool),
        do: %{tool: tool, enabled: enabled}
  rescue
    e ->
      Crane.FailSoft.record("actor_gate.routes", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("actor_gate.routes", {:exit, reason})
      []
  end

  def routes(_actor_id, _channel), do: []

  @spec catalog_block([%{tool: String.t(), enabled: [String.t()]}]) :: String.t()
  def catalog_block([]), do: ""

  def catalog_block(routes) do
    "### KEPT TO ANOTHER ACTOR (a call from this job is refused as a standing setting; to have one done, " <>
      "delegate with `actor_id` set to the actor named, and do not call find_capability for it)\n" <>
      Enum.map_join(routes, "\n", fn %{tool: tool, enabled: enabled} ->
        "  - #{tool}: #{Enum.join(enabled, ", ")}"
      end)
  end

  @spec hint(String.t(), String.t() | nil) :: String.t()
  def hint(tool, actor) do
    case refusal(tool, actor) do
      nil ->
        ""

      %{enabled: enabled} ->
        who = if is_binary(actor), do: "actor '#{actor}'", else: "a job with no resolvable actor"

        enabled_txt =
          case enabled do
            [] -> "no actor is enabled for it on this node"
            list -> "enabled: " <> Enum.join(list, ", ")
          end

        " Not for this actor, though: '#{tool}' keeps its own actor list and #{who} is not on it (#{enabled_txt}); " <>
          "a call from this job will be refused as a standing setting, not a transient error. " <>
          "To have it done, delegate with `actor_id` set to an enabled actor, or say what you found and let them act."
    end
  end
end
