# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Vendor.ReasoningLoop do
  @moduledoc """
  Repetition detection for text. The module measures how much of a text's later portion
  repeats earlier content. tail_repeat/1 lowercases and splits a binary into words, slides a
  12-word window across it, and returns the fraction of windows in the final quarter that
  match an earlier window, rounded to three decimals. It returns nil for non-binary input or
  text too short to measure. looping?/1 compares such a score against a fixed threshold.
  - tail_repeat/1: repeat fraction for the last quarter of the text, or nil
  - looping?/1: true when the score is at least 0.75
  - loop_at/0: returns the 0.75 threshold
  """

  @n 12
  @loop_at 0.75

  @spec tail_repeat(term()) :: float() | nil
  def tail_repeat(text) when is_binary(text) do
    words = text |> String.downcase() |> String.split()
    count = length(words) - @n + 1

    if count < 4 * @n do
      nil
    else
      start = div(count * 3, 4)

      {_seen, repeated} =
        words
        |> Enum.chunk_every(@n, 1, :discard)
        |> Enum.with_index()
        |> Enum.reduce({MapSet.new(), 0}, fn {shingle, i}, {seen, rep} ->
          key = :erlang.phash2(shingle, 4_294_967_296)
          rep = if i >= start and MapSet.member?(seen, key), do: rep + 1, else: rep
          {MapSet.put(seen, key), rep}
        end)

      Float.round(repeated / (count - start), 3)
    end
  end

  def tail_repeat(_), do: nil

  @spec looping?(float() | nil) :: boolean()
  def looping?(score) when is_float(score), do: score >= @loop_at
  def looping?(_), do: false

  @doc false
  def loop_at, do: @loop_at
end
