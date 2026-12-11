# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Naming.ToolNames do
  @moduledoc """
  Builds the diagnostic text returned when a tool name is not recognized. It collects tool
  descriptions from the expertise directory, keeping only entries with a string name along
  with their parameter lists, and lists the parameter keys the caller passed, ignoring keys
  that start with a double underscore. When the requested name, or its hyphenated form,
  matches a stored record, it reports that record, and if the record is a data store it adds a
  note pointing to the data_store tool. Directory lookups that raise or exit are recorded
  through the fail-soft mechanism and yield empty results instead of crashing, and if message
  formatting fails the bare unknown-tool text is returned.
  - candidates/0: returns %{name, params} maps for the tools the directory describes
  - unknown_message/2: returns the formatted unknown-tool message with suggestions
  """

  alias Crane.ExpertiseDirectoryServer, as: EDS

  @spec candidates() :: [map()]
  def candidates do
    EDS.describe_all_tools()
    |> Enum.filter(&(is_map(&1) and is_binary(Map.get(&1, :name))))
    |> Enum.map(&%{name: &1.name, params: Map.get(&1, :params) || []})
  rescue
    e ->
      Crane.FailSoft.record("tool_names.candidates", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("tool_names.candidates", {:exit, reason})
      []
  end

  @spec unknown_message(String.t(), map() | nil) :: String.t()
  def unknown_message(tool_name, params \\ %{}) do
    passed =
      case params do
        %{} = p ->
          p |> Map.keys() |> Enum.map(&to_string/1) |> Enum.reject(&String.starts_with?(&1, "__"))

        _ ->
          []
      end

    {records, note} = records(tool_name)

    Crane.Naming.message("unknown tool: #{tool_name}", tool_name, candidates(),
      kind: :tool,
      passed: passed,
      records: records,
      record_note: note
    )
  rescue
    _ -> "unknown tool: #{tool_name}"
  end

  defp records(tool_name) do
    [tool_name, String.replace(tool_name, "_", "-")]
    |> Enum.uniq()
    |> Enum.find_value({[], nil}, fn id ->
      case EDS.get_soul(id) do
        %{} = soul ->
          type = to_string(Map.get(soul, :type) || Map.get(soul, "type") || "record")

          note =
            if type == "store",
              do:
                "`#{id}` is a DATA STORE, not a tool: read it with `data_store` (store: #{inspect(id)}; action list_tables, query …).",
              else: nil

          {[id], note}

        _ ->
          nil
      end
    end)
  rescue
    _ -> {[], nil}
  catch
    :exit, _ -> {[], nil}
  end
end
