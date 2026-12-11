# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Routing.Allocation do
  @moduledoc """
  This module chooses whether a model call runs on the local or the remote LLM backend. It
  applies rules in a fixed order: backend availability, a stronger-model hint, whether the
  prompt exceeds the local token limit, a route remembered for the job, and finally the
  resource budget tier. It returns the chosen route with its reason, or an error when no
  backend is available. Routes are kept per job in the process dictionary, and a remote route
  once recorded is not replaced by a local one.
  - allocate/1 returns {:local | :remote, reason} or {:error, :no_llm_backend_available}.
  - sticky/1 returns the route recorded for a job id, or nil.
  - remember/2 records a route for a job id; a remote route overrides a local one, and an
    existing route is otherwise kept.
  """

  @type reason ::
          :local_unavailable
          | :remote_unavailable
          | :complex_hint
          | :context_exceeds_local
          | :sticky
          | :concurrency
          | :routine

  @spec allocate(map()) :: {:local | :remote, reason()} | {:error, :no_llm_backend_available}
  def allocate(ctx) do
    cond do
      not ctx.local? and not ctx.remote? -> {:error, :no_llm_backend_available}
      not ctx.local? -> {:remote, :local_unavailable}
      not ctx.remote? -> {:local, :remote_unavailable}
      ctx.stronger? -> {:remote, :complex_hint}
      exceeds_local?(ctx) -> {:remote, :context_exceeds_local}
      ctx.sticky in [:local, :remote] -> {ctx.sticky, :sticky}
      true -> by_load(ctx.signals, ctx.params)
    end
  end

  defp exceeds_local?(%{prompt_tokens: tokens, local_max_prompt_tokens: max}) do
    case resolve_tokens(tokens) do
      n when is_integer(n) and is_integer(max) -> n > max
      _ -> false
    end
  end

  defp resolve_tokens(fun) when is_function(fun, 0), do: fun.()
  defp resolve_tokens(other), do: other

  defp by_load(signals, params) do
    case Crane.ResourceBudget.tier(signals, params) do
      :contended -> {:remote, :concurrency}
      _exclusive_or_shared -> {:local, :routine}
    end
  end

  @doc false
  def sticky(job_id) when is_binary(job_id), do: Process.get({__MODULE__, job_id})
  def sticky(_), do: nil

  @doc false
  def remember(job_id, route) when is_binary(job_id) do
    case {sticky(job_id), route} do
      {nil, _} -> Process.put({__MODULE__, job_id}, route)
      {_, :remote} -> Process.put({__MODULE__, job_id}, :remote)
      _ -> :ok
    end

    :ok
  end

  def remember(_, _), do: :ok
end
