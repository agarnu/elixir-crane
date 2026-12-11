# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ShadowRouter do
  @moduledoc """
  This module records how a job would be routed by a shadow comparison alongside the handler
  that actually ran it. For a job type and payload it determines a capability, asks the
  expertise directory for the live dispatch decision, and looks for a worker-profile actor
  that the directory lists for that capability. It then compares that actor's handler with the
  actual handler. log_dispatch/4 does this asynchronously and appends a shadow_routing event
  to the event log, logging and discarding any failure. decide/3 computes the same result
  without writing anything.
  - The capability is the payload's capability value, falling back to the job type.
  - agreement is one of match, mismatch, unknown, or no_candidate.
  - live.mode is direct, agent, or not_found.
  """

  require Logger

  alias Crane.{EventLog, ExpertiseDirectoryServer}

  @spec log_dispatch(String.t(), String.t(), map(), module()) :: :ok
  def log_dispatch(job_id, type, payload, actual_handler) do
    Task.start(fn ->
      try do
        decision = decide(type, payload, actual_handler)

        EventLog.append("shadow_routing", "shadow_route", %{
          job_id: job_id,
          job_type: type,
          capability: decision.capability,
          actual_handler: inspect(actual_handler),
          live: decision.live,
          shadow: decision.shadow,
          agreement: decision.agreement
        })
      rescue
        e -> Logger.debug("[shadow_router] skipped: #{inspect(e)}")
      catch
        :exit, reason -> Logger.debug("[shadow_router] skipped (exit): #{inspect(reason)}")
      end
    end)

    :ok
  end

  @spec decide(String.t(), map(), module()) :: map()
  def decide(type, payload, actual_handler) do
    capability = shadow_capability(type, payload)
    actual_str = inspect(actual_handler)

    %{
      capability: capability,
      live: live_decision(capability),
      shadow: nil,
      agreement: nil
    }
    |> put_shadow_profile(capability, actual_str)
  end

  defp live_decision(capability) do
    case ExpertiseDirectoryServer.dispatch(capability) do
      {:direct, actor_id, module} ->
        %{mode: "direct", actor_id: actor_id, module: inspect(module)}

      {:agent, actor_id} ->
        %{mode: "agent", actor_id: actor_id}

      {:not_found} ->
        %{mode: "not_found"}
    end
  end

  defp put_shadow_profile(decision, capability, actual_str) do
    profile =
      ExpertiseDirectoryServer.who_knows(capability)
      |> Enum.find(fn a -> a.type == "worker-profile" end)

    case profile do
      nil ->
        %{decision | shadow: %{mode: "no_profile"}, agreement: "no_candidate"}

      %{id: actor_id} ->
        soul = ExpertiseDirectoryServer.get_soul(actor_id) || %{}
        soul_handler = Map.get(soul, :handler)
        model_profile = Map.get(soul, :model_profile)

        %{
          decision
          | shadow: %{
              actor_id: actor_id,
              model_profile: model_profile,
              handler: soul_handler
            },
            agreement:
              cond do
                is_nil(soul_handler) -> "unknown"
                to_string(soul_handler) == actual_str -> "match"
                true -> "mismatch"
              end
        }
    end
  end

  defp shadow_capability(type, payload) when is_map(payload) do
    Map.get(payload, "capability") || Map.get(payload, :capability) || type
  end

  defp shadow_capability(type, _payload), do: type
end
