# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Routing.TeachingDraw do
  @moduledoc """
  Decides whether a teaching-feedback signal applies to a job's incoming message, and records
  that decision. A message qualifies when its payload is a dialogue, it meets a minimum
  length, and the request reading came from the language model with no items extracted.
  Routing admits the check either through a configured channel list or through a probe grant.
  A positive decision is remembered per job in the process dictionary, and when it fires the
  module appends a routing_teaching event to the job's event log.
  - enabled?/0, channels/0, min_chars/0 and models/0 read settings under the :crane
    application
  - fires?/2 checks message length and the reading's source and items
  - applies?/3 runs the full eligibility and routing check
  - exclusions/1 and exclusions/2 filter model entries against the allowed list
  """

  alias Crane.EventLog
  alias Crane.Mandate.ProbeGrant

  @default_channels ["telegram_operator"]
  @default_min_chars 290
  @default_models []

  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:crane, :teaching_draw, :on) != :off

  @spec channels() :: [String.t()]
  def channels, do: Application.get_env(:crane, :teaching_draw_channels, @default_channels)

  @spec min_chars() :: pos_integer()
  def min_chars, do: Application.get_env(:crane, :teaching_draw_min_chars, @default_min_chars)

  @spec models() :: [String.t()]
  def models, do: Application.get_env(:crane, :teaching_draw_models, @default_models)

  def admission, do: {:signal, :teaching_feedback}

  @spec fires?(String.t() | nil, map()) :: boolean()
  def fires?(message, reading) when is_binary(message) and is_map(reading) do
    String.length(String.trim(message)) >= min_chars() and
      Map.get(reading, :source) == :llm and
      Map.get(reading, :all_items) == []
  end

  def fires?(_text, _reading), do: false

  @spec applies?(String.t() | nil, map(), String.t() | nil) :: boolean()
  def applies?(job_id, payload, message) do
    cond do
      not enabled?() -> false
      sticky?(job_id) -> true
      not eligible?(payload, message) -> false
      true -> routed_check(job_id, payload, message)
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @spec exclusions([String.t()]) :: [String.t()]
  def exclusions(entries) when is_list(entries) do
    allowed = models()
    Enum.reject(entries, &(&1 in allowed))
  end

  @spec exclusions([String.t()], [String.t()] | nil) :: [String.t()]
  def exclusions(entries, nil), do: exclusions(entries)

  def exclusions(entries, only) when is_list(entries) and is_list(only),
    do: Enum.uniq(exclusions(entries) ++ Enum.reject(entries, &(&1 in only)))

  @doc false
  def sticky?(job_id) when is_binary(job_id), do: Process.get({__MODULE__, job_id}) == true
  def sticky?(_), do: false

  defp eligible?(payload, message) when is_map(payload) and is_binary(message) do
    Map.get(payload, :dialogue) == true and String.length(String.trim(message)) >= min_chars()
  end

  defp eligible?(_payload, _text), do: false

  defp route(job_id, payload) do
    if Map.get(payload, :channel) in channels() do
      {:ok, :channel}
    else
      case ProbeGrant.admit("teaching_draw", job_id, payload) do
        {:ok, grant} -> {:ok, {:probe, grant}}
        _ -> :none
      end
    end
  end

  defp routed_check(job_id, payload, message) do
    case route(job_id, payload) do
      {:ok, route} -> check(job_id, message, route)
      :none -> false
    end
  end

  defp check(job_id, message, route) do
    reading = Crane.Jobs.RequestReading.requested(message)

    if fires?(message, reading) do
      mark(job_id, message, reading, route)
      true
    else
      false
    end
  end

  defp mark(job_id, message, reading, route) do
    if is_binary(job_id) do
      Process.put({__MODULE__, job_id}, true)

      probe =
        case route do
          {:probe, grant} ->
            ProbeGrant.record_use(grant, job_id)
            %{probe_grant: grant.id, channel: Map.get(grant.instance, "channel")}

          _ ->
            %{}
        end

      try do
        EventLog.append(
          "job:#{job_id}",
          "routing_teaching",
          Map.merge(probe, %{
            source: :teaching_feedback,
            models: models(),
            chars: String.length(String.trim(message)),
            reading_model: Map.get(reading, :model),
            deliverables: 0
          })
        )
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end
end
