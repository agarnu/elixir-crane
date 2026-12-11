# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.Wire do
  @moduledoc """
  Converts between a neutral request profile and the wire formats of two request shapes.
  encode/2 builds the request body for the shape named by the profile. System messages are
  moved into a separate field, image parts become image blocks (data URIs become base64
  sources), and keys listed in omit_params are dropped. decode/2 parses a response body. For
  the block shape, a body with a content list is normalized into a chat-completions style
  choices and usage layout, with stop reasons mapped to finish reasons such as stop, length,
  tool_calls, and content_filter. Error objects pass through, and other block-shape maps are
  reported as unrecognized. Chat-style bodies are returned as decoded JSON.

  - encode/2 and decode/2: build requests and parse responses
  - shape/1: selects the wire shape from wire_shape, defaulting to the chat-completions style
  - max_tokens_param: selects max_completion_tokens instead of max_tokens for the
    chat-completions shape
  - prompt_cache: adds an ephemeral cache_control marker to block-shape requests
  - omit_params: list of request keys to drop
  """

  @type shape :: :openai | :anthropic

  @spec encode(map(), map()) :: map()
  def encode(profile, fields) do
    profile
    |> shape()
    |> encode_shape(profile, fields)
    |> drop_omitted(Map.get(profile, :omit_params, []))
  end

  @spec shape(map()) :: shape()
  def shape(profile), do: Map.get(profile, :wire_shape) || :openai

  defp encode_shape(:openai, profile, fields) do
    limit_key =
      if Map.get(profile, :max_tokens_param) == :max_completion_tokens,
        do: :max_completion_tokens,
        else: :max_tokens

    %{:model => fields.model, :messages => fields.messages, limit_key => fields.max_tokens}
    |> put_present(:temperature, Map.get(fields, :temperature))
    |> put_present(:response_format, nonempty_map(Map.get(fields, :response_format)))
    |> put_present(:reasoning_effort, Map.get(fields, :reasoning_effort))
  end

  defp encode_shape(:anthropic, profile, fields) do
    {system, turns} = anthropic_messages(fields.messages)

    %{model: fields.model, messages: turns, max_tokens: fields.max_tokens}
    |> put_present(:temperature, Map.get(fields, :temperature))
    |> put_present(:system, system)
    |> put_present(
      :cache_control,
      if(Map.get(profile, :prompt_cache) == true, do: %{type: "ephemeral"})
    )
  end

  @spec decode(shape(), binary()) :: {:ok, map()} | {:error, term()}
  def decode(:anthropic, body) do
    case Jason.decode(body) do
      {:ok, %{"content" => blocks} = msg} when is_list(blocks) ->
        {:ok,
         %{
           "id" => msg["id"],
           "model" => msg["model"],
           "choices" => [
             %{
               "message" => %{"role" => "assistant", "content" => anthropic_text(blocks)},
               "finish_reason" => finish_reason(msg["stop_reason"]),
               "stop_reason" => msg["stop_reason"]
             }
           ],
           "usage" => msg["usage"]
         }}

      {:ok, %{"error" => _} = err} ->
        {:ok, err}

      {:ok, other} ->
        {:ok, %{"error" => %{"type" => "unrecognized_response_shape", "keys" => Map.keys(other)}}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def decode(_openai, body), do: Jason.decode(body)

  @spec anthropic_text([map()]) :: String.t()
  def anthropic_text(blocks) when is_list(blocks) do
    blocks
    |> Enum.filter(&(is_map(&1) and &1["type"] == "text" and is_binary(&1["text"])))
    |> Enum.map_join("", & &1["text"])
  end

  @spec finish_reason(String.t() | nil) :: String.t() | nil
  def finish_reason("end_turn"), do: "stop"
  def finish_reason("stop_sequence"), do: "stop"
  def finish_reason("max_tokens"), do: "length"
  def finish_reason("tool_use"), do: "tool_calls"
  def finish_reason("refusal"), do: "content_filter"
  def finish_reason(other), do: other

  defp anthropic_messages(messages) do
    {systems, turns} = Enum.split_with(messages, &(role(&1) == "system"))

    system =
      systems
      |> Enum.map(&text_of(content(&1)))
      |> Enum.reject(&(&1 == ""))
      |> case do
        [] -> nil
        parts -> Enum.join(parts, "\n\n")
      end

    {system, Enum.map(turns, &anthropic_turn/1)}
  end

  defp anthropic_turn(msg) do
    role = if role(msg) == "assistant", do: "assistant", else: "user"
    %{role: role, content: anthropic_content(content(msg))}
  end

  defp anthropic_content(text) when is_binary(text), do: text

  defp anthropic_content(parts) when is_list(parts) do
    Enum.flat_map(parts, &anthropic_block/1)
  end

  defp anthropic_content(nil), do: ""
  defp anthropic_content(other), do: to_string(other)

  defp anthropic_block(part) when is_map(part) do
    cond do
      is_binary(get(part, :text)) ->
        [%{type: "text", text: get(part, :text)}]

      url = image_url(part) ->
        [image_block(url)]

      true ->
        []
    end
  end

  defp anthropic_block(text) when is_binary(text), do: [%{type: "text", text: text}]
  defp anthropic_block(_), do: []

  defp image_url(part) do
    case get(part, :image_url) do
      %{} = m -> get(m, :url)
      url when is_binary(url) -> url
      _ -> nil
    end
  end

  defp image_block("data:" <> rest) do
    case String.split(rest, ";base64,", parts: 2) do
      [media_type, data] ->
        %{type: "image", source: %{type: "base64", media_type: media_type, data: data}}

      _ ->
        %{type: "text", text: "[unreadable image data URI]"}
    end
  end

  defp image_block(url), do: %{type: "image", source: %{type: "url", url: url}}

  defp text_of(text) when is_binary(text), do: text

  defp text_of(parts) when is_list(parts) do
    parts |> Enum.map(&get(&1, :text)) |> Enum.filter(&is_binary/1) |> Enum.join("\n")
  end

  defp text_of(_), do: ""
  defp role(msg), do: to_string(get(msg, :role) || "user")
  defp content(msg), do: get(msg, :content)

  defp get(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, Atom.to_string(key))
  defp get(_, _), do: nil

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp nonempty_map(%{} = m) when map_size(m) > 0, do: m
  defp nonempty_map(_), do: nil
  defp drop_omitted(payload, omit) when is_list(omit), do: Map.drop(payload, omit)

  defp drop_omitted(payload, _), do: payload
end
