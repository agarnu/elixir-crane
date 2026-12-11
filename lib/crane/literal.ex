# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Literal do
  @moduledoc """
  Separates quoted or prompt-headed literal spans from the operative part of a text. A span is
  a single, double, or curly-quoted run of at least three words, or a line that starts with the
  word prompt followed by a colon or equals sign.
  Quoted runs that fall inside a headed span are ignored. The module locates these spans with
  byte offsets, blanks them out to produce the operative text, and returns the span strings
  for callers that need them.
  - spans/1 returns the detected spans, each with its kind, text, and byte position, sorted by
    position.
  - operative/1 returns the text with spans replaced by spaces, or the original text when
    nothing word-like would remain.
  - texts/1 returns span strings only when segregation changes the input.
  - The :literal_segregation key under the :crane application (default true) turns segregation
    off, so operative/1 returns the input unchanged.
  """

  @min_words 3
  @quoted ~r/(?:^|(?<=[\s(\[{:,;=]))(?:'([^'\n]+?)'|"([^"\n]+?)"|“([^”\n]+?)”|‘([^’\n]+?)’)(?=$|[\s.,;:!?)\]}])/u
  @headed ~r/(?:^|(?<=[\s(\[{,;]))prompt\s*[:=]\s*[^\n]+/iu

  @type span :: %{
          kind: :quoted | :headed,
          text: String.t(),
          at: {non_neg_integer(), pos_integer()}
        }

  @spec spans(String.t() | nil) :: [span()]
  def spans(text) when is_binary(text) do
    headed =
      @headed
      |> Regex.scan(text, return: :index)
      |> Enum.map(fn [{s, l} | _] ->
        %{kind: :headed, text: binary_part(text, s, l), at: {s, l}}
      end)

    quoted =
      @quoted
      |> Regex.scan(text, return: :index)
      |> Enum.flat_map(fn [{s, l} | groups] ->
        body =
          groups
          |> Enum.find(fn {gs, _} -> gs >= 0 end)
          |> then(fn {gs, gl} -> binary_part(text, gs, gl) end)

        if word_count(body) >= @min_words and not inside?({s, l}, headed),
          do: [%{kind: :quoted, text: binary_part(text, s, l), at: {s, l}}],
          else: []
      end)

    Enum.sort_by(headed ++ quoted, fn %{at: {s, _}} -> s end)
  end

  def spans(_), do: []

  @spec operative(String.t() | nil) :: String.t()
  def operative(text) when is_binary(text) do
    if Application.get_env(:crane, :literal_segregation, true), do: operative!(text), else: text
  end

  def operative(_), do: ""

  defp operative!(text) do
    case spans(text) do
      [] ->
        text

      spans ->
        {out, last} =
          Enum.reduce(spans, {[], 0}, fn %{at: {s, l}}, {acc, pos} ->
            {[" " | [binary_part(text, pos, s - pos) | acc]], s + l}
          end)

        rest =
          [binary_part(text, last, byte_size(text) - last) | out]
          |> Enum.reverse()
          |> IO.iodata_to_binary()

        if String.match?(rest, ~r/\w/u), do: rest, else: text
    end
  end

  @spec texts(String.t() | nil) :: [String.t()]
  def texts(text) do
    if is_binary(text) and operative(text) != text,
      do: text |> spans() |> Enum.map(& &1.text),
      else: []
  end

  defp word_count(s), do: s |> String.split(~r/\s+/u, trim: true) |> length()

  defp inside?({s, l}, outer),
    do: Enum.any?(outer, fn %{at: {os, ol}} -> s >= os and s + l <= os + ol end)
end
