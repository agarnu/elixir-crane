# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.Provenance do
  @moduledoc """
  Builds a provenance summary for a job, showing where it came from and what it was asked to
  do. It collects the channel, conversation, parent job, and topic from the job's stored
  metadata, plus the model or models recorded in its recent model-call events. It also
  extracts a short, truncated line from the originating request. If the lookup fails, the
  error is recorded and a minimal map containing only the job id is returned. An empty or
  non-binary job id yields nil.
  - of_job/2 returns the provenance map for a job id, with nil values removed.
  - asked/1 returns the first non-empty line after the original-message marker, cut to 160
    characters.
  - The meta_fn and events_fn options let callers replace the metadata and event sources.
  """

  alias Crane.{ContextBuffer, EventLog}

  @asked_max 160
  @model_event "vendor_llm_call"
  @model_read_limit 400
  @original_message "[Original message]\n"

  @spec of_job(String.t() | nil, keyword()) :: map() | nil
  def of_job(job_id, opts \\ [])

  def of_job(job_id, opts) when is_binary(job_id) and job_id != "" do
    meta_fn = Keyword.get(opts, :meta_fn, &ContextBuffer.get_job_meta/1)
    events_fn = Keyword.get(opts, :events_fn, &EventLog.recent(&1, @model_read_limit))

    case meta_fn.(job_id) do
      %{} = meta ->
        %{
          "job" => job_id,
          "channel" => text(meta[:channel]),
          "conversation" => text(meta[:conversation_id]),
          "model" => models_of(events_fn.("job:" <> job_id)),
          "asked" => asked(meta[:root_goal] || meta[:goal]),
          "parent_job" => text(meta[:parent_job]),
          "topic" => text(meta[:topic_id])
        }
        |> Map.reject(fn {_k, v} -> is_nil(v) end)

      _ ->
        %{"job" => job_id}
    end
  rescue
    e ->
      Crane.FailSoft.record("provenance.of_job", e)
      %{"job" => job_id}
  catch
    :exit, reason ->
      Crane.FailSoft.record("provenance.of_job", {:exit, reason})
      %{"job" => job_id}
  end

  def of_job(_job_id, _opts), do: nil

  @spec asked(term()) :: String.t() | nil
  def asked(goal) when is_binary(goal) do
    line =
      goal
      |> String.split(@original_message)
      |> List.last()
      |> String.split("\n", trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.find(&(&1 != ""))

    case line do
      nil ->
        nil

      l ->
        if String.length(l) > @asked_max, do: String.slice(l, 0, @asked_max - 1) <> "…", else: l
    end
  end

  def asked(_), do: nil

  defp models_of(events) when is_list(events) do
    events
    |> Enum.flat_map(fn event ->
      data = Map.get(event, :payload) || %{}

      case to_string(Map.get(event, :type)) == @model_event && (data[:model] || data["model"]) do
        m when is_binary(m) and m != "" -> [m]
        _ -> []
      end
    end)
    |> Enum.frequencies()
    |> Enum.sort_by(fn {model, n} -> {-n, model} end)
    |> case do
      [] -> nil
      [{model, _n}] -> model
      several -> Enum.map_join(several, ", ", fn {model, n} -> "#{model} ×#{n}" end)
    end
  end

  defp models_of(_), do: nil

  defp text(v) when is_binary(v) and v != "", do: v
  defp text(v) when is_atom(v) and not is_nil(v) and not is_boolean(v), do: Atom.to_string(v)
  defp text(_), do: nil
end
