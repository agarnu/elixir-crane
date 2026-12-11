# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Routing.RecordStep do
  @moduledoc """
  Decides whether the most recent observation in a turn list comes from a configured
  record-fetching tool that succeeded, and adds an optional reasoning-room hint to a preset.
  Its settings come from the application environment, with defaults for the tool list and
  exclusion list. When room mode is on, the hint is appended to any existing hint text on the
  preset. Otherwise the preset is returned unchanged.
  - record_step?/1 returns true when the last observation's tool name is in the configured
    tools and its content has ok set to true.
  - add_room/1 sets the :hint key on a preset only when room mode is on.
  - tools/0, room_mode/0 and exclude/0 read the :record_step_tools, :record_room_mode and
    :record_step_exclude settings.
  - room_line/0 returns the hint text.
  """

  @default_tools ~w(job_record)
  @default_exclude []

  @room_line "The result above is a record you fetched. Before the JSON, reason it through inside " <>
               "<think></think> tags: that text is discarded, never delivered, and has no word limit. " <>
               "Then write the JSON exactly as the protocol asks."

  @spec tools() :: [String.t()]
  def tools, do: Application.get_env(:crane, :record_step_tools, @default_tools)

  @spec room_mode() :: :on | :off
  def room_mode,
    do: if(Application.get_env(:crane, :record_room_mode, :off) == :on, do: :on, else: :off)

  @spec exclude() :: [String.t()]
  def exclude, do: Application.get_env(:crane, :record_step_exclude, @default_exclude)

  @spec room_line() :: String.t()
  def room_line, do: @room_line

  @spec record_step?([map()]) :: boolean()
  def record_step?(turns) when is_list(turns) do
    case Enum.reverse(turns) |> Enum.find(&(Map.get(&1, :role) == "observation")) do
      %{meta: meta, content: content} when is_map(meta) ->
        tool = Map.get(meta, :tool_name) || Map.get(meta, "tool_name")
        is_binary(tool) and tool in tools() and ok?(content)

      _ ->
        false
    end
  end

  def record_step?(_), do: false

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false

  @spec add_room(map()) :: map()
  def add_room(preset) when is_map(preset) do
    if room_mode() == :on do
      Map.update(preset, :hint, @room_line, fn
        h when is_binary(h) and h != "" -> String.trim("#{h}\n#{@room_line}")
        _ -> @room_line
      end)
    else
      preset
    end
  end
end
