# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.Instructions do
  @moduledoc """
  Reads sender instructions about whether results may be delivered and represents them as
  delivery units with a stance of withhold or deliver, the quoted text, a timestamp, the
  channel and conversation, and a hash of the source message. The effective unit is the most
  recent one, and a withhold stance blocks tools classed as delivery tools. Units are gathered
  from a job's carried constraints, the conversation's recent turns, and the original message,
  and they can be passed to child jobs or assigned to open obligations. Read failures are
  recorded fail-soft and yield no units.
  - units_for/2 turns message text into delivery units.
  - units_for_job/1 collects a job's units from its constraints, standing turns, and original
    message.
  - denial_reason/2 refuses a delivery tool call while the effective stance is withhold.
  - carry_for_child/3 passes units to a child job, de-duplicated by kind and message hash.
  - Config keys: :delivery_instructions, :instruction_reading_prefetch, and :delivery_tools.
  """

  require Logger

  alias Crane.Channels.ConversationHistory
  alias Crane.Jobs.InstructionReading
  alias Crane.Jobs.Obligations

  @kind "delivery"
  @issued_by "sender"

  @type unit :: %{String.t() => term()}

  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:crane, :delivery_instructions, true) != false

  @spec units_for(String.t() | term(), keyword()) :: [unit()]
  def units_for(text, opts \\ [])

  def units_for(text, opts) when is_binary(text) do
    case InstructionReading.read_delivery(
           text,
           Keyword.take(opts, [:job_id, :complete_fn, :refresh, :memo_only])
         ) do
      %{delivery: stance, quote: quote, source: source} when stance in [:withhold, :deliver] ->
        [
          %{
            "kind" => @kind,
            "stance" => Atom.to_string(stance),
            "quote" => quote || String.slice(String.trim(text), 0, 400),
            "at" => Keyword.get(opts, :at) || DateTime.to_iso8601(DateTime.utc_now()),
            "issued_by" => @issued_by,
            "channel" => stringish(Keyword.get(opts, :channel)),
            "conversation_id" => stringish(Keyword.get(opts, :conversation_id)),
            "source" => Atom.to_string(source),
            "message_sha" => sha(text)
          }
        ]

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("instructions.units_for", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("instructions.units_for", {:exit, reason})
      []
  end

  def units_for(_, _), do: []

  @spec turn_meta(String.t() | term(), String.t() | nil, term(), keyword()) :: map()
  def turn_meta(text, channel, conversation_id, opts \\ []) do
    case units_for(text, Keyword.merge(opts, channel: channel, conversation_id: conversation_id)) do
      [] -> %{}
      units -> %{"instructions" => units}
    end
  end

  @spec prefetch(String.t() | term(), String.t() | nil) :: :ok
  def prefetch(text, channel) when is_binary(text) and byte_size(text) > 0 do
    if ConversationHistory.enabled?(channel) and
         Application.get_env(:crane, :instruction_reading_prefetch, true) do
      Crane.Background.start(:instruction_prefetch, fn ->
        InstructionReading.read_delivery(text)
      end)
    end

    :ok
  rescue
    _ -> :ok
  end

  def prefetch(_, _), do: :ok

  @spec standing(String.t() | nil, term()) :: [unit()]
  def standing(channel, conversation_id)
      when is_binary(channel) and not is_nil(conversation_id) do
    if ConversationHistory.enabled?(channel) do
      channel
      |> ConversationHistory.recent(conversation_id)
      |> Enum.flat_map(&units_of_turn/1)
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("instructions.standing", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("instructions.standing", {:exit, reason})
      []
  end

  def standing(_, _), do: []

  @spec units_of_turn(map() | term()) :: [unit()]
  def units_of_turn(%{} = turn) do
    case Map.get(turn, "instructions") || Map.get(turn, :instructions) do
      list when is_list(list) -> Enum.filter(list, &unit?/1)
      _ -> []
    end
  end

  def units_of_turn(_), do: []

  @spec effective([unit()]) :: unit() | nil
  def effective(units) when is_list(units) do
    units
    |> Enum.filter(&unit?/1)
    |> Enum.filter(&(Map.get(&1, "stance") in ["withhold", "deliver"]))
    |> Enum.max_by(&Map.get(&1, "at", ""), fn -> nil end)
  end

  def effective(_), do: nil

  @spec withholding([unit()]) :: unit() | nil
  def withholding(units) do
    case effective(units) do
      %{"stance" => "withhold"} = u -> u
      _ -> nil
    end
  end

  @spec units_for_job(map()) :: [unit()]
  def units_for_job(payload) when is_map(payload) do
    channel = get(payload, :channel)
    conv = conversation_of(payload)

    carried =
      case get(payload, :constraints) do
        %{} = c ->
          units_of_turn(%{
            "instructions" => Map.get(c, "instructions") || Map.get(c, :instructions)
          })

        _ ->
          []
      end

    own =
      if get(payload, :dialogue) == true do
        payload
        |> get(:goal)
        |> Crane.Channels.Intake.original_message()
        |> units_for(channel: channel, conversation_id: conv, job_id: get(payload, :job_id))
      else
        []
      end

    carried ++ standing(channel, conv) ++ own
  rescue
    e ->
      Crane.FailSoft.record("instructions.units_for_job", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("instructions.units_for_job", {:exit, reason})
      []
  end

  def units_for_job(_), do: []

  @spec carry_for_child(String.t(), String.t() | nil, String.t() | nil) :: [unit()]
  def carry_for_child(parent_job_id, root_goal, channel) when is_binary(parent_job_id) do
    meta = Crane.ContextBuffer.get_job_meta(parent_job_id) || %{}
    constraints = Map.get(meta, :constraints) || %{}

    carried =
      units_of_turn(%{
        "instructions" =>
          Map.get(constraints, "instructions") || Map.get(constraints, :instructions)
      })

    own =
      with true <- enabled?(),
           true <- is_binary(channel) and channel != "",
           true <- is_binary(root_goal) and String.contains?(root_goal, "[Original message]"),
           message when message != "" <-
             root_goal |> Crane.Channels.Intake.original_message() |> String.trim() do
        units_for(message,
          channel: channel,
          conversation_id: Map.get(meta, :conversation_id),
          job_id: parent_job_id,
          memo_only: true
        )
      else
        _ -> []
      end

    (carried ++ own)
    |> Enum.filter(&unit?/1)
    |> Enum.uniq_by(&{Map.get(&1, "kind"), Map.get(&1, "message_sha")})
  rescue
    e ->
      Crane.FailSoft.record("instructions.carry_for_child", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("instructions.carry_for_child", {:exit, reason})
      []
  end

  def carry_for_child(_, _, _), do: []

  @spec denial_reason(map(), String.t()) :: {:instruction, unit(), String.t()} | nil
  def denial_reason(payload, tool_name) when is_map(payload) and is_binary(tool_name) do
    with true <- enabled?(),
         true <- not is_nil(conversation_of(payload)),
         true <- delivery_tool?(tool_name),
         %{} = unit <- withholding(units_for_job(payload)) do
      {:instruction, unit, reason(unit, tool_name)}
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def denial_reason(_, _), do: nil

  @spec reason(unit(), String.t()) :: String.t()
  def reason(unit, tool_name) do
    "'#{tool_name}' is refused: the sender's standing instruction for this conversation is " <>
      "not to deliver — \"#{Map.get(unit, "quote")}\" (#{clock(Map.get(unit, "at"))}). " <>
      "Do the work and report where the result is; do not send it. This holds until the sender asks for delivery."
  end

  @spec assign_to_opened(map(), String.t(), map()) :: unit() | nil
  def assign_to_opened(payload, root, %{handle: handle})
      when is_map(payload) and is_binary(root) do
    with true <- enabled?(),
         %{} = unit <- withholding(units_for_job(payload)),
         {:ok, _} <- Obligations.assign(root, handle, [unit]) do
      unit
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def assign_to_opened(_, _, _), do: nil

  @spec withholding_for_watch(map()) :: unit() | nil
  def withholding_for_watch(%{handle: handle} = w) do
    if enabled?() do
      assigned = handle |> Obligations.entries_for_handle() |> Enum.flat_map(&units_of_turn/1)

      origin =
        case Map.get(w, :message) do
          m when is_binary(m) and m != "" ->
            units_for(m,
              channel: Map.get(w, :channel),
              conversation_id: Map.get(w, :conversation_id),
              at: Map.get(w, :opened_at)
            )

          _ ->
            []
        end

      withholding(
        assigned ++ standing(Map.get(w, :channel), Map.get(w, :conversation_id)) ++ origin
      )
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def withholding_for_watch(_), do: nil

  @known_delivery_tools ["send_media"]

  @spec delivery_tool?(String.t()) :: boolean()
  def delivery_tool?(tool_name) when is_binary(tool_name) do
    case Application.get_env(:crane, :delivery_tools) do
      names when is_list(names) ->
        tool_name in names

      _ ->
        tool_name in @known_delivery_tools or reaches_media_out?(tool_name)
    end
  end

  def delivery_tool?(_), do: false

  defp reaches_media_out?(tool_name) do
    case Crane.ExpertiseDirectoryServer.resolve_tool_module(tool_name) do
      module when is_atom(module) and not is_nil(module) ->
        case Crane.Tool.Manifest.of(module) do
          %Crane.Tool.Manifest{} = m -> :media_out in Crane.Tool.Manifest.total_reach(m)
          _ -> false
        end

      _ ->
        false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc false
  def unit?(%{"kind" => @kind, "stance" => s, "quote" => q}) when is_binary(s) and is_binary(q),
    do: true

  def unit?(_), do: false

  defp clock(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> Calendar.strftime(dt, "%H:%M")
      _ -> at
    end
  end

  defp clock(_), do: "?"

  defp sha(text),
    do: :crypto.hash(:sha256, text) |> Base.encode16(case: :lower) |> binary_part(0, 16)

  defp stringish(nil), do: nil
  defp stringish(x) when is_binary(x), do: x
  defp stringish(x) when is_atom(x), do: Atom.to_string(x)
  defp stringish(x), do: to_string(x)

  defp conversation_of(payload) do
    case get(payload, :conversation_id) do
      nil -> get(payload, :tree_conversation_id)
      conv -> conv
    end
  end

  defp get(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
