# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RepeatGuard do
  @moduledoc """
  Detects when a job's reasoning loop is repeating tool calls without making progress, and
  produces the warning, halt, and closing-turn text the loop shows to the model. It chooses a
  ceiling per call: a default ceiling, or a higher polling ceiling when the handle being
  polled has appeared in an earlier observation from another tool. It fingerprints each
  observation and counts consecutive identical calls that return the same fingerprint, and it
  also tracks identical calls whose results keep changing. It can serve a cached result for a
  stalled read-only call and summarizes the job's own successful calls so a final answer can
  be written from them.
  - policy/4 selects the kind, ceiling, and whether the handle is corroborated.
  - track/3 counts stalled calls by comparing observation fingerprints.
  - halt?/2 and final_warning?/2 compare that count against the ceiling.
  - churn_halt?/2 and churn_warning?/2 handle identical parameters with changing results.
  - Ceilings are read from the :crane application environment, with built-in defaults.
  """

  @default_ceiling 3
  @poll_ceiling 10
  @churn_ceiling 12
  @min_handle_length 6

  @type policy :: %{
          kind: :default | :poll,
          ceiling: pos_integer(),
          handle: String.t() | nil,
          corroborated: boolean()
        }

  @spec policy(map() | nil, map(), [map()], String.t()) :: policy()
  def policy(%{kind: :poll, handle: handle_param}, params, turns, tool_name) do
    handle = Map.get(params || %{}, handle_param)

    if handle_corroborated?(turns, tool_name, handle) do
      %{kind: :poll, ceiling: poll_ceiling(), handle: handle, corroborated: true}
    else
      %{kind: :poll, ceiling: default_ceiling(), handle: handle, corroborated: false}
    end
  end

  def policy(_decl, _params, _turns, _tool_name) do
    %{kind: :default, ceiling: default_ceiling(), handle: nil, corroborated: false}
  end

  @spec handle_corroborated?([map()], String.t(), term()) :: boolean()
  def handle_corroborated?(turns, tool_name, handle)
      when is_binary(handle) and byte_size(handle) >= @min_handle_length do
    Enum.any?(turns, fn t ->
      Map.get(t, :role) == "observation" and
        get_in(t, [:meta, :tool_name]) not in [tool_name, "done", nil] and
        String.contains?(inspect(Map.get(t, :content)), handle)
    end)
  end

  def handle_corroborated?(_turns, _tool_name, _handle), do: false

  @spec call_key(module() | nil, term()) :: term()
  def call_key(module, params) when is_atom(module) and not is_nil(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :repeat_key, 1),
      do: module.repeat_key(params),
      else: params
  rescue
    _ -> params
  end

  def call_key(_module, params), do: params

  @spec progress_fingerprint(map()) :: non_neg_integer()
  def progress_fingerprint(observation) when is_map(observation) do
    :erlang.phash2(%{
      ok: Map.get(observation, :ok),
      value: Map.get(observation, :value),
      error: Map.get(observation, :error),
      failure_class: Map.get(observation, :failure_class)
    })
  end

  @spec track(map(), {String.t(), map()}, map()) :: {non_neg_integer(), non_neg_integer()}
  def track(payload, current_call, observation) do
    obs_fp = progress_fingerprint(observation)

    stalled? =
      Map.get(payload, :last_tool_call) == current_call and
        obs_fp == Map.get(payload, :last_obs_fp)

    count = if stalled?, do: Map.get(payload, :no_progress_count, 0) + 1, else: 0
    {count, obs_fp}
  end

  @spec serve_from_record?(map(), {String.t(), term()}, policy() | nil, boolean()) :: boolean()
  def serve_from_record?(payload, current_call, %{kind: :default}, true) do
    Map.get(payload, :last_tool_call) == current_call and
      Map.get(payload, :no_progress_count, 0) >= 1 and
      Map.get(payload, :last_obs_fp) == progress_fingerprint(served_observation(payload, nil))
  end

  def serve_from_record?(_payload, _current_call, _policy, _read_only?), do: false

  @spec served_observation(map(), term()) :: map()
  def served_observation(payload, budget),
    do: %{ok: true, value: Map.get(payload, :last_result), budget_remaining: budget}

  @spec halt?(non_neg_integer(), policy()) :: boolean()
  def halt?(no_progress_count, %{ceiling: ceiling}), do: no_progress_count >= ceiling

  @spec final_warning?(non_neg_integer(), policy()) :: boolean()
  def final_warning?(no_progress_count, %{ceiling: ceiling}),
    do: no_progress_count == ceiling - 1

  @spec halt_reason(policy()) :: :no_progress | :poll_exhausted
  def halt_reason(%{kind: :poll, corroborated: true}), do: :poll_exhausted
  def halt_reason(_policy), do: :no_progress

  @spec track_identical(map(), {String.t(), map()}) :: non_neg_integer()
  def track_identical(payload, current_call) do
    if Map.get(payload, :last_tool_call) == current_call,
      do: Map.get(payload, :identical_call_streak, 0) + 1,
      else: 0
  end

  @spec churn_halt?(non_neg_integer(), policy()) :: boolean()
  def churn_halt?(_streak, %{kind: :poll, corroborated: true}), do: false
  def churn_halt?(streak, _policy), do: streak >= churn_ceiling()

  @spec churn_warning?(non_neg_integer(), policy()) :: boolean()
  def churn_warning?(_streak, %{kind: :poll, corroborated: true}), do: false
  def churn_warning?(streak, _policy), do: streak == churn_ceiling() - 1

  @spec churn_result_text(String.t(), non_neg_integer(), term()) :: String.t()
  def churn_result_text(tool_name, streak, last_result) do
    "Stopped after #{streak + 1} consecutive calls to '#{tool_name}' with identical parameters: " <>
      "each returned a different result, but #{streak + 1} identical requests in a row is repetition, " <>
      "not progress toward the goal — the work that remained needed a different call. " <>
      "Last result: #{clip(last_result)}"
  end

  @spec churn_warning_text(String.t(), non_neg_integer()) :: String.t()
  def churn_warning_text(tool_name, streak) do
    "REPETITION WARNING: your last #{streak + 1} calls to '#{tool_name}' used identical parameters. " <>
      "The results differ, but repeating the same request again will stop this job. If the goal " <>
      "needs something else, make a different call now; if you already have what it needs, call " <>
      "done with your best current answer."
  end

  @doc false
  def churn_ceiling,
    do: Application.get_env(:crane, :repeat_guard_churn_ceiling, @churn_ceiling)

  @spec halt_result_text(policy(), String.t(), non_neg_integer(), term()) :: String.t()
  def halt_result_text(%{kind: :poll, corroborated: true} = policy, tool_name, count, last_result) do
    "Stopped after #{count + 1} identical status checks: the operation polled by " <>
      "'#{tool_name}' (handle #{inspect(policy.handle)}) had not completed and each check " <>
      "returned the same pending result. The operation may still finish on its own — " <>
      "this handle is real, so report it onward rather than treating this as a failure. " <>
      "Last result: #{clip(last_result)}"
  end

  def halt_result_text(_policy, tool_name, count, last_result) do
    "Stopped: #{count + 1} consecutive calls to '#{tool_name}' with identical parameters " <>
      "returned identical results — no progress was being made, and repeating the call " <>
      "again could not have produced new information. Last result: #{clip(last_result)}"
  end

  @spec closing_turn_text(String.t(), non_neg_integer(), [String.t()]) :: String.t()
  def closing_turn_text(tool_name, count, held) do
    held_part =
      case held do
        [] ->
          "This job holds no successful result to write from."

        lines ->
          "This job holds, from its own successful calls: " <> Enum.join(lines, "; ") <> "."
      end

    "CLOSING TURN: #{count + 1} consecutive calls to '#{tool_name}' with identical parameters " <>
      "returned identical results, and no tool will run for you again in this job — the next " <>
      "call to any tool ends it with no answer. Your only move is `done`. " <>
      held_part <>
      " Write the answer to the task from those results, each claim naming the step it rests " <>
      "on; whatever they do not answer is `partial`, named — not guessed; do not report a " <>
      "call you did not make."
  end

  @held_max 12
  @held_value_chars 48

  @spec held_lines([map()]) :: [String.t()]
  def held_lines(turns) when is_list(turns) do
    {found, _} =
      Enum.reduce(turns, {[], nil}, fn t, {acc, call} ->
        role = Map.get(t, :role) || Map.get(t, "role")

        cond do
          role == "tool_call" ->
            {acc, t}

          role == "observation" and is_map(call) and ok_turn?(t) ->
            case held_call(call) do
              {tool, params} when tool != "done" ->
                step = (Map.get(call, :meta) || Map.get(call, "meta") || %{}) |> step_of()
                {[held_line(tool, params, step) | acc], nil}

              _ ->
                {acc, nil}
            end

          true ->
            {acc, nil}
        end
      end)

    found |> Enum.reverse() |> Enum.take(-@held_max)
  rescue
    e ->
      Crane.FailSoft.record("repeat_guard.held_lines", e)
      []
  end

  def held_lines(_), do: []

  defp ok_turn?(%{content: %{ok: true}} = t),
    do: is_nil(Map.get(Map.get(t, :meta) || %{}, :failure_class))

  defp ok_turn?(%{content: %{"ok" => true}}), do: true
  defp ok_turn?(_), do: false

  defp held_call(%{content: c}) when is_binary(c) do
    case Jason.decode(c) do
      {:ok, %{"tool" => tool} = m} when is_binary(tool) -> {tool, held_params(m["params"])}
      _ -> nil
    end
  end

  defp held_call(%{content: %{} = c}) do
    case c[:tool] || c["tool"] do
      tool when is_binary(tool) -> {tool, held_params(c[:params] || c["params"])}
      _ -> nil
    end
  end

  defp held_call(_), do: nil

  defp held_params(%{} = p), do: Map.new(p, fn {k, v} -> {to_string(k), v} end)
  defp held_params(_), do: %{}

  defp step_of(%{step: n}) when is_integer(n), do: n
  defp step_of(%{"step" => n}) when is_integer(n), do: n
  defp step_of(_), do: nil

  defp held_line(tool, params, step) do
    shown =
      params
      |> Enum.sort()
      |> Enum.map_join(" ", fn {k, v} ->
        v =
          if is_binary(v) or is_number(v) or is_boolean(v),
            do: to_string(v),
            else: Jason.encode!(v)

        v = String.replace(v, ~r/\s+/, " ")

        v =
          if String.length(v) > @held_value_chars,
            do: String.slice(v, 0, @held_value_chars - 1) <> "…",
            else: v

        "#{k}=#{v}"
      end)

    base = if shown == "", do: tool, else: "#{tool} #{shown}"
    if is_integer(step), do: "#{base} (step #{step})", else: base
  end

  @spec warning_text(policy(), String.t(), non_neg_integer()) :: String.t()
  def warning_text(%{kind: :poll, corroborated: true} = policy, tool_name, count) do
    "PROGRESS WARNING: #{count + 1} consecutive '#{tool_name}' checks of " <>
      "#{inspect(policy.handle)} have returned the same pending result. One more identical " <>
      "result and this job will be stopped. If the operation is genuinely still running, " <>
      "consider calling done now and reporting the pending handle so the result can be " <>
      "picked up later."
  end

  def warning_text(_policy, tool_name, count) do
    "PROGRESS WARNING: your last #{count + 1} calls to '#{tool_name}' were identical and " <>
      "returned identical results — nothing new is being learned. One more identical " <>
      "result and this job will be stopped. Change the call, use a different tool, or " <>
      "call done with your best current answer."
  end

  @doc false
  def default_ceiling,
    do: Application.get_env(:crane, :repeat_guard_no_progress_ceiling, @default_ceiling)

  @doc false
  def poll_ceiling,
    do: Application.get_env(:crane, :repeat_guard_poll_ceiling, @poll_ceiling)

  defp clip(term) do
    text = if is_binary(term), do: term, else: inspect(term)

    if String.length(text) > 400, do: String.slice(text, 0, 400) <> "…", else: text
  end
end
