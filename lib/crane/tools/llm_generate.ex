# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.LlmGenerate do
  @moduledoc """
  Tool implementation that generates text from a single prompt in a fresh context, with an
  optional system message and no job history. It checks that the prompt is non-empty, clamps
  max_tokens to 1 through 4096 and temperature to 0.0 through 2.0, and neutralises the prompt
  and system text before building the chat messages. The completion is requested through
  Crane.ToolCompletion under the job's id, with a timeout derived from max_tokens. The
  response carries content, token count, route, model, and a truncated flag. A circuit-breaker
  rejection is reported as an execution error, and other completion failures are reported as
  timeouts.
  - execute/1: runs generation; requires "prompt" and the injected "__job_id__"
  - build_messages/2: assembles the system and user messages
  - describe/0: exposes the parameters and defaults
  - manifest/0: declares reach as llm_routed
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:llm_routed])
  end

  @default_max_tokens 1024
  @max_max_tokens 4096
  @default_temperature 0.5

  @impl true
  def describe do
    %{
      name: "llm_generate",
      capabilities: [
        "long-text-generation",
        "content-creation",
        "creative-writing",
        "document-drafting"
      ],
      description:
        "Text in a fresh context (prompt + optional system, no job history). Default 1024, max 4096 tokens.",
      params: [
        %{
          name: "prompt",
          type: "string",
          required: true,
          description: "the generation prompt",
          default: nil
        },
        %{
          name: "system",
          type: "string",
          required: false,
          description: "optional system message to set context/role",
          default: nil
        },
        %{
          name: "max_tokens",
          type: "integer",
          required: false,
          description: "max tokens to generate (default 1024, max 4096)",
          default: @default_max_tokens
        },
        %{
          name: "temperature",
          type: "float",
          required: false,
          description: "sampling temperature (default 0.5)",
          default: @default_temperature
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "prompt" => prompt} = params)
      when is_binary(prompt) do
    if String.trim(prompt) == "" do
      {:error, :schema, "prompt cannot be empty"}
    else
      max_tokens =
        params
        |> Map.get("max_tokens", @default_max_tokens)
        |> min(@max_max_tokens)
        |> max(1)

      temperature =
        params
        |> Map.get("temperature", @default_temperature)
        |> max(0.0)
        |> min(2.0)

      messages = build_messages(Map.get(params, "system"), prompt)

      opts = %{
        max_tokens: max_tokens,
        temperature: temperature,
        timeout_ms: max_tokens * 200 + 10_000
      }

      case Crane.ToolCompletion.chat(job_id, messages, opts, purpose: :llm_generate) do
        {:ok, %{content: text, tokens: n, route: route, model: model, truncated: truncated}} ->
          {:ok, %{content: text, tokens: n, route: route, model: model, truncated: truncated}}

        {:error, {:llm_budget, reason}} ->
          {:error, :execution, "LLM circuit breaker active: #{inspect(reason)}"}

        {:error, reason} ->
          {:error, :timeout, "LLM call failed: #{inspect(reason)}"}
      end
    end
  end

  @doc false
  def build_messages(system, prompt) do
    prompt = Crane.LlmPrompt.neutralised_content(prompt)

    case system do
      nil ->
        [%{role: "user", content: prompt}]

      "" ->
        [%{role: "user", content: prompt}]

      sys when is_binary(sys) ->
        [
          %{role: "system", content: Crane.LlmPrompt.neutralised_content(sys)},
          %{role: "user", content: prompt}
        ]

      sys ->
        [%{role: "system", content: sys}, %{role: "user", content: prompt}]
    end
  end

  def execute(%{"prompt" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_),
    do: {:error, :schema, "missing required param 'prompt'"}
end
