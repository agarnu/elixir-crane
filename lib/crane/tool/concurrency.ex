# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tool.Concurrency do
  @moduledoc """
  Interprets the concurrency declaration that a tool carries in its manifest. A declaration is
  one of :width, :sequenced or :unspecified, and normalize/1 maps nil to :unspecified and
  raises on any other value. of_tool/1 reads a tool's declared value from its manifest and
  returns :unknown when the tool or manifest cannot be resolved. for_capability/1 combines the
  declarations of the tool entries that an expertise directory lists for a capability: any
  sequenced tool makes the capability sequenced, all width tools make it width, and anything
  else is unspecified. batch_advice/1 groups numbered tasks by their capability's concurrency,
  and advice_text/1 builds a note explaining that sequenced pieces run one after another
  whatever the batch width.
  """

  alias Crane.Tool.Manifest

  @values [:width, :sequenced, :unspecified]

  @type value :: :width | :sequenced | :unspecified

  def values, do: @values

  @spec normalize(term()) :: value()
  def normalize(nil), do: :unspecified
  def normalize(v) when v in @values, do: v

  def normalize(other) do
    raise ArgumentError,
          "malformed concurrency declaration: #{inspect(other)} — expected :width, :sequenced or :unspecified"
  end

  @spec of_tool(String.t()) :: value() | :unknown
  def of_tool(tool_name) when is_binary(tool_name) do
    case Crane.Permissions.manifest_for(tool_name) do
      {:ok, %Manifest{concurrency: c}} -> c
      _ -> :unknown
    end
  rescue
    _ -> :unknown
  catch
    :exit, _ -> :unknown
  end

  def of_tool(_), do: :unknown

  @spec for_capability(String.t() | nil) :: value()
  def for_capability(capability) when is_binary(capability) and capability != "" do
    declared =
      capability
      |> Crane.ExpertiseDirectoryServer.who_knows()
      |> Enum.filter(&(Map.get(&1, :type) == "tool"))
      |> Enum.map(&of_tool(&1.id))
      |> Enum.reject(&(&1 == :unknown))

    cond do
      declared == [] -> :unspecified
      :sequenced in declared -> :sequenced
      Enum.all?(declared, &(&1 == :width)) -> :width
      true -> :unspecified
    end
  rescue
    _ -> :unspecified
  catch
    :exit, _ -> :unspecified
  end

  def for_capability(_), do: :unspecified

  @spec batch_advice([map()]) :: %{
          sequenced: [pos_integer()],
          width: [pos_integer()],
          unspecified: [pos_integer()]
        }
  def batch_advice(tasks) when is_list(tasks) do
    tasks
    |> Enum.with_index(1)
    |> Enum.reduce(%{sequenced: [], width: [], unspecified: []}, fn {task, i}, acc ->
      key = for_capability(Map.get(task, "capability") || Map.get(task, :capability))
      Map.update!(acc, key, &(&1 ++ [i]))
    end)
  end

  @spec advice_text(map()) :: String.t()
  def advice_text(%{sequenced: [_ | _] = idx}) do
    " Note: task#{if length(idx) > 1, do: "s", else: ""} #{Enum.map_join(idx, ", ", &"##{&1}")} route#{if length(idx) == 1, do: "s", else: ""} " <>
      "to an operation that sequences itself (one shared device or service): those pieces run one after another " <>
      "whatever this batch said, so width buys nothing there — collect them with the same join, and next time " <>
      "start such pieces one at a time."
  end

  def advice_text(_), do: ""
end
