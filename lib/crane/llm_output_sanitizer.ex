# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LlmOutputSanitizer do
  @moduledoc """
  Cleans text produced by a language model by removing chat-template control markers that can
  leak into the output. It strips role and channel headers from several template formats,
  drops standalone control tokens, and trims surrounding whitespace. If a stripped response
  begins with a bare JSON key that names a tool, it restores the missing opening brace. Each
  repair applied is recorded as a tag so callers can see what changed.
  - control_tokens/0 returns the list of recognized control token strings.
  - leaked_tokens/1 returns the recognized control tokens found in a text, without changing
    it.
  - sanitize/1 returns {cleaned_text, repair_tags}, with tags such as :harmony_header,
    :chatml_header, :llama_header, :control_tokens, and :orphan_key_prefix.
  """
  @control_tokens ~w(
    <|start|> <|end|> <|message|> <|channel|> <|constrain|> <|return|> <|call|>
    <|im_start|> <|im_end|> <|endoftext|> <|eot_id|> <|eom_id|>
    <|start_header_id|> <|end_header_id|> <|begin_of_text|> <|end_of_text|>
    <|python_tag|>
  )

  @role "(?:assistant|system|user|developer|tool)"
  @channel_word "(?:final|analysis|commentary)"
  @constrain_type "(?:json|text)"
  @recipient "(?:to=[A-Za-z0-9_.\\-]{1,64})"
  @sp "[ \\t]*"

  @harmony_start ~r/<\|start\|>#{@sp}#{@role}?#{@sp}#{@recipient}?#{@sp}(?:<\|channel\|>#{@sp}#{@channel_word}?#{@sp}#{@recipient}?#{@sp})?(?:<\|constrain\|>#{@sp}#{@constrain_type}?#{@sp})?(?:<\|message\|>)?/
  @harmony_channel ~r/<\|channel\|>#{@sp}#{@channel_word}?#{@sp}#{@recipient}?#{@sp}(?:<\|constrain\|>#{@sp}#{@constrain_type}?#{@sp})?(?:<\|message\|>)?/
  @chatml_header ~r/<\|im_start\|>#{@sp}#{@role}?#{@sp}\r?\n?/
  @llama_header ~r/<\|start_header_id\|>#{@sp}#{@role}?#{@sp}<\|end_header_id\|>#{@sp}(?:\r?\n){0,2}/
  @orphan_key ~r/\A\s*[A-Za-z_][A-Za-z0-9_]{0,19}"\s*:/

  @spec control_tokens() :: [String.t()]
  def control_tokens, do: @control_tokens

  @spec leaked_tokens(String.t()) :: [String.t()]
  def leaked_tokens(text) when is_binary(text) do
    Enum.filter(@control_tokens, &String.contains?(text, &1))
  end

  @spec sanitize(String.t()) :: {String.t(), [atom()]}
  def sanitize(text) when is_binary(text) do
    {text, []}
    |> apply_re(@harmony_start, :harmony_header)
    |> apply_re(@harmony_channel, :harmony_header)
    |> apply_re(@chatml_header, :chatml_header)
    |> apply_re(@llama_header, :llama_header)
    |> drop_control_tokens()
    |> trim()
    |> repair_orphan_object()
  end

  defp apply_re({text, repairs}, re, tag) do
    case Regex.replace(re, text, "") do
      ^text -> {text, repairs}
      replaced -> {replaced, add(repairs, tag)}
    end
  end

  defp drop_control_tokens({text, repairs}) do
    Enum.reduce(@control_tokens, {text, repairs}, fn token, {t, r} ->
      case String.replace(t, token, "") do
        ^t -> {t, r}
        replaced -> {replaced, add(r, :control_tokens)}
      end
    end)
  end

  defp trim({text, []}), do: {text, []}
  defp trim({text, repairs}), do: {String.trim(text), repairs}

  defp repair_orphan_object({text, repairs}) do
    cond do
      repairs == [] -> {text, repairs}
      not Regex.match?(@orphan_key, text) -> {text, repairs}
      not String.contains?(text, "tool\"") -> {text, repairs}
      true -> {"{\"" <> String.trim_leading(text), add(repairs, :orphan_key_prefix)}
    end
  end

  defp add(repairs, tag), do: if(tag in repairs, do: repairs, else: repairs ++ [tag])
end
