# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Routing.ProfileShape do
  @moduledoc """
  This module assigns a profile shape to a routing step, choosing one of three shapes
  (record_question, gap_classification, code_reading) or nil when none applies. It owns the
  list of known shapes and the rules that map a step payload, its prior turns, and its message
  to a shape. A payload with a gap_triage map yields gap_classification, a code_reading flag
  yields code_reading, and a dialogue step whose message names another record, after a
  successful observation from a record-reading tool, yields record_question. Any error during
  classification yields nil.
  - shapes/0 lists the known shape names.
  - known?/1 checks whether a term is a known shape.
  - for_step/3 returns the shape for a payload, its turns, and its message.
  - read_a_record?/1 checks prior turns for a successful observation from a record-reading
    tool.
  """

  alias Crane.Routing.RecordStep

  @record_question "record_question"
  @gap_classification "gap_classification"
  @code_reading "code_reading"
  @shapes [@record_question, @gap_classification, @code_reading]

  @spec shapes() :: [String.t()]
  def shapes, do: @shapes

  @spec known?(term()) :: boolean()
  def known?(s), do: s in @shapes

  @spec for_step(map(), [map()], String.t() | nil) :: String.t() | nil
  def for_step(payload, turns, message) when is_map(payload) do
    cond do
      is_map(Map.get(payload, :gap_triage)) ->
        @gap_classification

      Map.get(payload, :code_reading) == true ->
        @code_reading

      Map.get(payload, :dialogue) == true and is_binary(message) and
        Crane.BoardSnapshot.names_other_record?(message) and read_a_record?(turns) ->
        @record_question

      true ->
        nil
    end
  rescue
    _ -> nil
  end

  def for_step(_payload, _turns, _text), do: nil

  @spec read_a_record?([map()]) :: boolean()
  def read_a_record?(turns) when is_list(turns) do
    tools = RecordStep.tools()

    Enum.any?(turns, fn
      %{role: "observation", meta: meta, content: content} when is_map(meta) ->
        tool = Map.get(meta, :tool_name) || Map.get(meta, "tool_name")
        is_binary(tool) and tool in tools and ok?(content)

      _ ->
        false
    end)
  end

  def read_a_record?(_), do: false

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false
end
