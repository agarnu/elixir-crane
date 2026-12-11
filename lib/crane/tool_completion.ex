# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ToolCompletion do
  @moduledoc """
  Selects the backend for tool-loop completions and returns results in one common shape. The
  :tool_completion_route setting, defaulting to routed, sends each request to the local LLM
  adapter or to the routed completion service. Local results are normalized to content,
  truncated, finish_reason, route, model and tokens, and a non-binary completion becomes an
  error. Routed calls get the job_id and a draw_profile added to their metadata, based on the
  call's purpose and a sticky-criticality check.
  - route/0 returns :local or :routed from the :tool_completion_route setting.
  - chat/4 sends a message list to the chosen backend.
  - complete/4 wraps a prompt as one neutralised user message on the routed path.
  """

  alias Crane.{LlmAdapter, LlmPrompt, RoutedCompletion}

  @type result :: %{
          content: String.t(),
          truncated: boolean(),
          finish_reason: String.t() | nil,
          route: :local | :remote,
          model: String.t() | nil,
          tokens: non_neg_integer() | nil
        }

  @spec route() :: :routed | :local
  def route do
    case Application.get_env(:crane, :tool_completion_route, :routed) do
      :local -> :local
      _ -> :routed
    end
  end

  @spec chat(String.t() | nil, [map()], map(), keyword()) :: {:ok, result()} | {:error, term()}
  def chat(job_id, messages, opts, meta \\ []) when is_list(messages) and is_map(opts) do
    case route() do
      :local -> job_id |> LlmAdapter.chat_complete(messages, opts) |> normalize_local()
      :routed -> RoutedCompletion.chat(messages, opts, routed_meta(meta, job_id))
    end
  end

  @spec complete(String.t() | nil, String.t(), map(), keyword()) ::
          {:ok, result()} | {:error, term()}
  def complete(job_id, prompt, opts, meta \\ []) when is_binary(prompt) and is_map(opts) do
    case route() do
      :local ->
        job_id |> LlmAdapter.complete(prompt, opts) |> normalize_local()

      :routed ->
        RoutedCompletion.chat(
          [%{role: "user", content: LlmPrompt.neutralised_content(prompt)}],
          opts,
          routed_meta(meta, job_id)
        )
    end
  end

  defp normalize_local({:ok, %{content: content} = res}) when is_binary(content) do
    {:ok,
     %{
       content: content,
       truncated: Map.get(res, :truncated, false),
       finish_reason: Map.get(res, :finish_reason),
       route: :local,
       model: Map.get(res, :model),
       tokens: Map.get(res, :tokens_predicted)
     }}
  end

  defp normalize_local({:ok, other}), do: {:error, {:empty_completion, other}}
  defp normalize_local({:error, _} = err), do: err

  defp routed_meta(meta, job_id) do
    explicit =
      Keyword.get(meta, :routing_profile) ||
        if(Crane.Routing.Criticality.sticky?(job_id), do: :stronger)

    meta
    |> Keyword.put(:job_id, job_id)
    |> Keyword.put(
      :draw_profile,
      Crane.Routing.Criticality.purpose_profile(Keyword.get(meta, :purpose), explicit)
    )
  end
end
