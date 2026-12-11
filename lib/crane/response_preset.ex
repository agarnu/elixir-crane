# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ResponsePreset do
  @moduledoc """
  Chooses a response preset for the next model turn in the reasoning loop, based on the
  current step and how the previous observation ended. It derives a small feature map from the
  turn history and step budget, then maps those features to a pattern name, a max token limit,
  an instruction hint, and a confidence score. The wrap-up pattern applies once the step count
  reaches the lesser of the maximum steps minus one and a fixed cap.
  - predict/1 returns a preset map with pattern, max_tokens, hint, and confidence.
  - extract_features/2 builds step, max_steps, prev_outcome, prev_tool, and retries_left from
    the turns and step info.
  - The previous outcome is classified as success, failure, or malformed, where malformed
    requires a malformed_output failure from the __llm__ tool.
  """

  require Logger
  @wrap_up_at 22

  @type preset :: %{
          pattern: atom(),
          max_tokens: pos_integer(),
          hint: String.t(),
          confidence: float()
        }

  @spec predict(map()) :: preset()
  def predict(features) do
    cond do
      features.step == 1 ->
        %{
          pattern: :first_step,
          max_tokens: 400,
          confidence: 0.8,
          hint: "Respond with exactly one JSON tool call. No explanation outside the JSON."
        }

      features.prev_outcome == :malformed ->
        %{
          pattern: :recovery,
          max_tokens: 350,
          confidence: 0.9,
          hint:
            "Your previous response was not valid JSON. Respond with ONLY the JSON object, nothing else."
        }

      features.prev_outcome == :failure ->
        %{
          pattern: :recovery,
          max_tokens: 400,
          confidence: 0.7,
          hint:
            "The previous tool call failed. Respond with one JSON tool call using a different approach."
        }

      features.prev_outcome == :success and
          features.step >= min(features.max_steps - 1, @wrap_up_at) ->
        %{
          pattern: :done,
          max_tokens: 500,
          confidence: 0.7,
          hint: "If the task is complete, respond with the done tool. Keep it concise."
        }

      features.prev_outcome == :success ->
        %{
          pattern: :tool_call,
          max_tokens: 400,
          confidence: 0.7,
          hint: "Respond with exactly one JSON tool call. No explanation outside the JSON."
        }

      true ->
        %{pattern: :reasoning, max_tokens: 500, confidence: 0.3, hint: ""}
    end
  end

  @spec extract_features(list(map()), map()) :: map()
  def extract_features(turns, step_info) do
    last_obs =
      turns
      |> Enum.filter(fn t -> t.role == "observation" end)
      |> List.last()

    prev_outcome =
      case last_obs do
        nil ->
          nil

        %{content: %{ok: true}} ->
          :success

        %{content: %{failure_class: :malformed_output}, meta: %{tool_name: "__llm__"}} ->
          :malformed

        %{content: %{ok: false}} ->
          :failure

        _ ->
          nil
      end

    prev_tool =
      case last_obs do
        nil -> nil
        %{meta: %{tool_name: t}} -> t
        _ -> nil
      end

    %{
      step: step_info.step,
      max_steps: step_info.max_steps,
      prev_outcome: prev_outcome,
      prev_tool: prev_tool,
      retries_left: step_info.budget.retries
    }
  end
end
