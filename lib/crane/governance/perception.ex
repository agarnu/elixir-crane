# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.Perception do
  @moduledoc """
  Builds an optional prompt line that tells an actor how many governance votes are open for
  it. It returns nil unless the :governance_perception_enabled application setting is true,
  the payload carries a non-empty actor id, and at least one open pipeline is in scope for
  that actor with no effective position recorded. Any exception or throw during this lookup
  also yields nil, so it never disrupts prompt construction.
  - prompt_line/2 returns the governance notice string or nil
  - The count covers pipelines with status :open whose scope member predicate accepts the
    actor, or which have no member predicate
  - A scope predicate that raises is treated as out of scope
  """

  alias Crane.Governance.Pipeline
  alias Crane.Governance.PipelineServer

  @spec prompt_line(String.t(), map()) :: String.t() | nil
  def prompt_line(_job_id, payload) do
    with true <- enabled?(),
         actor when is_binary(actor) and actor != "" <- actor_id(payload) do
      case awaiting(actor) do
        0 ->
          nil

        n ->
          votes = if n == 1, do: "1 open vote awaits", else: "#{n} open votes await"

          "[governance] #{votes} your position (use governance_board to see them, cast_position to vote)"
      end
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp enabled?, do: Application.get_env(:crane, :governance_perception_enabled, false) == true

  defp actor_id(payload) when is_map(payload), do: payload[:actor_id] || payload["actor_id"]
  defp actor_id(_), do: nil

  defp awaiting(actor) do
    PipelineServer.list()
    |> Enum.count(fn p ->
      p.status == :open and in_scope?(p, actor) and
        Pipeline.effective_position(p, actor) == nil
    end)
  end

  defp in_scope?(%Pipeline{scope: %{member?: nil}}, _actor), do: true

  defp in_scope?(%Pipeline{scope: %{member?: pred}}, actor) when is_function(pred, 1) do
    pred.(actor)
  rescue
    _ -> false
  end

  defp in_scope?(_p, _actor), do: true
end
