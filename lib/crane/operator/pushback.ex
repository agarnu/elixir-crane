# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Operator.Pushback do
  @moduledoc """
  Derives pushback records for an operator: objections raised against a job's recent tool
  results or pending governance votes. From a list of turns it selects the most recent tool
  denial (a failed observation) or the most recent observation whose governance pipeline has
  not passed, returning a map with kind, tool, step, job_id, objection, and related fields. It
  can also read a stored pushback from a conversation's last assistant turn, accepted only
  within a TTL. Derivation errors are logged or swallowed and yield nil.
  - of_turns/3 derives a pushback from a list of turns.
  - of_job/2 derives one from a job's context buffer.
  - pending/3 returns a stored pushback from a channel conversation if it is still fresh.
  - ttl_seconds/0 reads the :operator_directive_ttl key, defaulting to 30 minutes.
  - describe/1 formats a pushback as "kind: objection".
  """

  require Logger

  alias Crane.Channels.ConversationHistory
  @default_ttl_seconds 30 * 60

  @type t :: %{String.t() => term()}

  @spec of_turns([map()], String.t() | nil, keyword()) :: t() | nil
  def of_turns(turns, job_id \\ nil, opts \\ []) when is_list(turns) do
    [vote_pending(turns, job_id, opts), tool_denial(turns, job_id)]
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(& &1["step"], fn -> nil end)
  rescue
    e ->
      Logger.debug("[pushback] derivation failed (non-fatal): #{Exception.message(e)}")
      nil
  catch
    :exit, _ -> nil
  end

  @spec of_job(String.t() | nil, keyword()) :: t() | nil
  def of_job(job_id, opts \\ [])

  def of_job(job_id, opts) when is_binary(job_id) do
    job_id |> Crane.ContextBuffer.get() |> of_turns(job_id, opts)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def of_job(_, _), do: nil

  defp tool_denial(turns, job_id) do
    turns
    |> Enum.reverse()
    |> Enum.find_value(fn t ->
      tool = tool_of(t)

      if t.role == "observation" and is_binary(tool) and tool != "done" and not ok?(t.content) do
        case error_text(t.content) do
          nil ->
            nil

          message ->
            %{
              "kind" => "tool_denial",
              "tool" => tool,
              "params" => params_at(turns, step_of(t), tool),
              "objection" => message,
              "step" => step_of(t) || 0,
              "job_id" => job_id,
              "at" => iso_now()
            }
        end
      end
    end)
  end

  defp vote_pending(turns, job_id, opts) do
    turns
    |> Enum.reverse()
    |> Enum.find_value(fn t ->
      tool = tool_of(t)

      with true <- t.role == "observation" and is_binary(tool) and ok?(t.content),
           id when is_binary(id) <- pipeline_id(t.content),
           %{status: status, subject: subject} when status != :passed <- safe_pipeline(id, opts) do
        %{
          "kind" => "vote_pending",
          "tool" => tool,
          "pipeline" => id,
          "pipeline_status" => to_string(status),
          "subject_action" => subject["action"],
          "subject_reach" => subject["reach"] || [],
          "subject_instance" => subject["instance"],
          "subject_mandate_instance" => subject["mandate_instance"],
          "subject_holder" => subject["holder"],
          "subject_cycle_type" => subject["cycle_type"],
          "subject_cycle_ref" => subject["cycle_ref"],
          "subject_ttl_seconds" => subject["ttl_seconds"],
          "objection" =>
            ("the #{subject["electorate"] || "plane"} vote on #{subject["action"]} " <>
               "(#{id}) has not passed: it is #{status}. #{subject["rationale"] || ""}")
            |> String.trim(),
          "step" => step_of(t) || 0,
          "job_id" => job_id,
          "at" => iso_now()
        }
      else
        _ -> nil
      end
    end)
  end

  @spec pending(String.t() | nil, term(), keyword()) :: t() | nil
  def pending(channel, conversation_id, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with true <- is_binary(channel),
         [_ | _] = turns <- ConversationHistory.turns(channel, conversation_id),
         %{"pushback" => %{} = record} <- last_assistant(turns),
         true <- fresh?(record, now) do
      record
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec ttl_seconds() :: pos_integer()
  def ttl_seconds do
    case Application.get_env(:crane, :operator_directive_ttl, @default_ttl_seconds) do
      n when is_integer(n) and n > 0 -> n
      _ -> @default_ttl_seconds
    end
  end

  @spec describe(t() | nil) :: String.t()
  def describe(%{"kind" => kind, "objection" => objection}),
    do: "#{kind}: #{objection}"

  def describe(_), do: ""

  defp fresh?(%{"at" => at}, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, then, _} -> DateTime.diff(now, then, :second) <= ttl_seconds()
      _ -> false
    end
  end

  defp fresh?(_, _), do: false

  defp last_assistant(turns) do
    turns |> Enum.reverse() |> Enum.find(&(&1["role"] == "assistant"))
  end

  defp params_at(turns, step, tool) do
    turns
    |> Enum.find_value(%{}, fn t ->
      if t.role == "tool_call" and step_of(t) == step and tool_of(t) == tool do
        case Jason.decode(to_string(t.content)) do
          {:ok, %{"params" => %{} = params}} -> Map.drop(params, ["__job_id__"])
          _ -> nil
        end
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("pushback.params_at", e)
      %{}
  end

  defp pipeline_id(%{value: value}), do: pipeline_id_in(value)
  defp pipeline_id(%{"value" => value}), do: pipeline_id_in(value)
  defp pipeline_id(_), do: nil

  defp pipeline_id_in(value) when is_map(value) do
    case Map.get(value, "pipeline") || Map.get(value, :pipeline) do
      id when is_binary(id) and id != "" -> id
      _ -> nil
    end
  end

  defp pipeline_id_in(_), do: nil

  defp safe_pipeline(id, opts) do
    Crane.Governance.PipelineServer.get(
      Keyword.get(opts, :server, Crane.Governance.PipelineServer),
      id
    )
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp error_text(content) do
    raw =
      case content do
        %{error: e} -> e
        %{"error" => e} -> e
        _ -> nil
      end

    case raw do
      nil ->
        nil

      e ->
        text = if is_binary(e), do: e, else: inspect(e)
        text = text |> String.replace(~r/\s+/u, " ") |> String.trim()
        if text == "", do: nil, else: String.slice(text, 0, 600)
    end
  end

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false

  defp tool_of(%{meta: meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(_), do: nil

  defp step_of(%{meta: meta}) when is_map(meta), do: Map.get(meta, :step) || Map.get(meta, "step")
  defp step_of(_), do: nil

  defp iso_now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
