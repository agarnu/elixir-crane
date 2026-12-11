# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.LlmComplete do
  @moduledoc """
  Tool module that exposes the llm_complete capability, letting a job make a language-model
  call as an internal sub-step such as summarizing, analyzing provided material, or drafting
  an artifact. It declares the tool's manifest, description, and parameters (prompt,
  max_tokens defaulting to 4000, and temperature defaulting to 0.3), and the description tells
  callers that generated text is not delivered to the user. Execution requires an injected job
  id, delegates the call to Crane.ToolCompletion.complete with a 600000 ms timeout, and
  returns the content, token count, route, model, and truncation flag. A missing job id or
  prompt yields a schema error, and a failed completion yields an execution error.

  - manifest/0: declares reach as llm_routed.
  - describe/0: name, capabilities, description, and parameter specs.
  - execute/1: runs the completion for a job and maps results to tool return tuples.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(reach: [:llm_routed])
  end

  @default_max_tokens 4000

  @impl true
  def describe do
    %{
      name: "llm_complete",
      capabilities: ["text-completion", "summarization", "analysis", "text-generation"],
      description:
        "Calls the language model with a prompt, for generating text as a " <>
          "sub-step of a larger task (summarizing a document, drafting an " <>
          "artifact, analyzing provided material). NOT for answering the user " <>
          "or composing a reply — text generated here is not delivered to " <>
          "anyone. Answer the user via the done tool's result param instead.",
      params: [
        %{
          name: "prompt",
          type: "string",
          required: true,
          description: "the prompt text",
          default: nil
        },
        %{
          name: "max_tokens",
          type: "integer",
          required: false,
          description: "max tokens to generate",
          default: @default_max_tokens
        },
        %{
          name: "temperature",
          type: "float",
          required: false,
          description: "sampling temperature",
          default: 0.3
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "prompt" => prompt} = params) do
    opts = %{
      max_tokens: Map.get(params, "max_tokens", @default_max_tokens),
      temperature: Map.get(params, "temperature", 0.3),
      timeout_ms: 600_000
    }

    case Crane.ToolCompletion.complete(job_id, prompt, opts, purpose: :llm_complete) do
      {:ok, %{content: text, tokens: n, route: route, model: model, truncated: truncated}} ->
        {:ok, %{content: text, tokens: n, route: route, model: model, truncated: truncated}}

      {:error, reason} ->
        {:error, :execution, "LLM call failed: #{inspect(reason)}"}
    end
  end

  def execute(%{"prompt" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_), do: {:error, :schema, "missing required param 'prompt'"}
end
