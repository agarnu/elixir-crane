# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.PendingCorrection do
  @moduledoc """
  Finds the correction still owed after a tool rejected its arguments. Given a list of turns
  and a status of blocked or partial, it returns the most recent observation that failed with
  a schema failure class and was routed to a tool, unless the error is a sanctioned ending
  that names that status. An entry is cleared when the same tool is called again with
  different parameters. The module also builds the rework message that quotes the tool's
  correction text and a one-line evidence summary. It keeps no state of its own; each call
  works only on the turns it receives.
  - find/2 returns a map with tool, step, and error, or nil
  - rework_message/1 builds the instruction text and quotes up to 1500 characters of the error
  - evidence_line/1 returns a one-line summary of the error, cut to 160 characters
  """

  @statuses ["blocked", "partial"]

  @type pending :: %{tool: String.t(), step: non_neg_integer() | nil, error: String.t()}

  @spec find([map()], String.t()) :: pending() | nil
  def find(turns, status) when is_list(turns) and status in @statuses do
    turns
    |> Enum.reduce({%{}, %{}}, &walk/2)
    |> elem(1)
    |> Map.values()
    |> Enum.max_by(&(&1.step || 0), fn -> nil end)
    |> case do
      nil -> nil
      p -> Map.delete(p, :params)
    end
  end

  def find(_, _), do: nil

  defp walk(%{role: "tool_call"} = t, {calls, pending}) do
    case tool_of(t) do
      nil ->
        {calls, pending}

      "done" ->
        {calls, pending}

      tool ->
        params = call_params(t)

        pending =
          case Map.get(pending, tool) do
            %{params: refused} when refused != params -> Map.delete(pending, tool)
            _ -> pending
          end

        {Map.put(calls, tool, params), pending}
    end
  end

  defp walk(%{role: "observation", content: %{} = obs} = t, {calls, pending}) do
    meta = Map.get(t, :meta) || %{}
    tool = Map.get(meta, :tool_name)

    if tool not in [nil, "done"] and correction?(obs, meta) do
      entry = %{
        tool: tool,
        step: Map.get(meta, :step),
        error: error_text(obs),
        params: Map.get(calls, tool, %{})
      }

      {calls, Map.put(pending, tool, entry)}
    else
      {calls, pending}
    end
  end

  defp walk(_, acc), do: acc

  defp correction?(obs, meta) do
    Map.get(obs, :ok) == false and
      schema?(Map.get(meta, :failure_class) || Map.get(obs, :failure_class)) and
      Map.get(meta, :routed_to) not in [nil, ""] and
      not sanctioned_ending?(error_text(obs))
  end

  defp sanctioned_ending?(error), do: Regex.match?(~r/\bstatus\s+"?(blocked|partial)\b/i, error)

  defp schema?(fc), do: fc in [:schema, "schema"]

  defp tool_of(%{meta: %{tool_name: tool}}) when is_binary(tool), do: tool
  defp tool_of(_), do: nil

  defp call_params(%{content: content}) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"params" => p}} when is_map(p) -> key(p)
      _ -> %{}
    end
  end

  defp call_params(%{content: %{"params" => p}}) when is_map(p), do: key(p)
  defp call_params(%{content: %{params: p}}) when is_map(p), do: key(p)
  defp call_params(_), do: %{}

  defp key(params),
    do: params |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.delete("intent")

  defp error_text(obs) do
    case Map.get(obs, :error) do
      e when is_binary(e) -> e
      nil -> ""
      e -> inspect(e)
    end
  end

  @quote_limit 1_500

  @spec rework_message(pending()) :: String.t()
  def rework_message(%{tool: tool, step: step, error: error}) do
    "Not ended yet — one check first. #{at(step)}'#{tool}' did not refuse your request: the tool " <>
      "checked the call's arguments and returned it to you to correct, and its answer says what to " <>
      "change. Its words: \"#{clip(error)}\" Apply that correction — change what it names, or call " <>
      "the tool it names instead; the same call again is returned the same way. If, having read it, you " <>
      "cannot apply it, call done again and say which part you could not apply and why; that " <>
      "ending is accepted."
  end

  @spec evidence_line(pending()) :: String.t()
  def evidence_line(%{tool: tool, step: step, error: error}),
    do: "#{tool}@#{step || "?"}: #{String.slice(error, 0, 160)}"

  defp at(nil), do: "Your last "
  defp at(step), do: "Step #{step}'s "

  defp clip(text) do
    if String.length(text) > @quote_limit,
      do: String.slice(text, 0, @quote_limit) <> " …",
      else: text
  end
end
