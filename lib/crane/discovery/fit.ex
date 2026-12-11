# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Discovery.Fit do
  @moduledoc """
  This module decides whether a candidate's needed resources are covered by what is available.
  It parses needs and availability from maps, lists, or free text into counts of resource
  kinds, and it can infer media kinds (image, audio, video) from file references in text by
  their extension. It returns a verdict of fits, unknown, or a map of shortfalls, and it can
  move candidates with shortfalls to the end of a list. Rendering helpers produce short
  readable summaries of needs and shortfalls.
  - parse_have/1 and parse_needs/1 normalize input into kind-to-count maps.
  - observe/1 counts media file references found in text, grouped by kind.
  - check/3 compares needs with availability in :stated or :observed mode.
  - demote/1 moves candidates whose fit is a shortfall to the end of the list.
  - render/2 and render_short/1 format needs, gives, and shortfalls as text.
  """

  @type needs :: %{String.t() => pos_integer()} | nil
  @type have :: %{String.t() => non_neg_integer()} | nil
  @type verdict :: :fits | :unknown | {:short, %{String.t() => pos_integer()}}
  @file_ref ~r{[\w./~+-]+\.(png|jpe?g|webp|gif|bmp|tiff?|wav|mp3|flac|ogg|mp4|mov|webm|mkv)\b}i
  @media %{
    "png" => "image",
    "jpg" => "image",
    "jpeg" => "image",
    "webp" => "image",
    "gif" => "image",
    "bmp" => "image",
    "tif" => "image",
    "tiff" => "image",
    "wav" => "audio",
    "mp3" => "audio",
    "flac" => "audio",
    "ogg" => "audio",
    "mp4" => "video",
    "mov" => "video",
    "webm" => "video",
    "mkv" => "video"
  }

  @numbers %{
    "a" => 1,
    "an" => 1,
    "one" => 1,
    "single" => 1,
    "two" => 2,
    "both" => 2,
    "pair" => 2,
    "three" => 3,
    "four" => 4,
    "five" => 5,
    "six" => 6,
    "seven" => 7,
    "eight" => 8,
    "nine" => 9,
    "ten" => 10,
    "no" => 0,
    "zero" => 0
  }

  @spec parse_have(term()) :: have()
  def parse_have(nil), do: nil
  def parse_have(""), do: nil

  def parse_have(%{} = m) do
    m
    |> Enum.flat_map(fn {k, v} ->
      case count(v) do
        nil -> []
        n -> [{kind(k), n}]
      end
    end)
    |> merge()
  end

  def parse_have(list) when is_list(list) do
    list
    |> Enum.filter(&(is_binary(&1) or is_atom(&1)))
    |> Enum.map(&{kind(&1), 1})
    |> merge()
  end

  def parse_have(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.split(~r/\s*(?:,|;|\+|&|\band\b|\bplus\b)\s*/, trim: true)
    |> Enum.flat_map(fn part ->
      case String.split(part, ~r/\s+/, trim: true) do
        [n, k | _] -> [{kind(k), count(n) || 1}]
        [k] -> [{kind(k), 1}]
        _ -> []
      end
    end)
    |> merge()
  end

  def parse_have(_), do: nil

  @spec parse_needs(term()) :: needs()
  def parse_needs(nil), do: nil
  def parse_needs(other), do: parse_have(other) || %{}

  @spec observe(String.t() | nil) :: have()
  def observe(text) when is_binary(text) do
    Regex.scan(@file_ref, text)
    |> Enum.map(fn [whole, ext | _] ->
      {String.downcase(whole), Map.get(@media, String.downcase(ext))}
    end)
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.map(fn {_ref, kind} -> {kind, 1} end)
    |> merge()
  end

  def observe(_), do: nil

  @spec check(needs(), have(), :stated | :observed) :: verdict()
  def check(needs, have, mode \\ :stated)
  def check(nil, _have, _mode), do: :unknown
  def check(_needs, nil, _mode), do: :unknown

  def check(needs, have, mode) when is_map(needs) and is_map(have) do
    short =
      for {k, n} <- needs,
          mode == :stated or Map.has_key?(have, k),
          (missing = n - Map.get(have, k, 0)) > 0,
          into: %{},
          do: {k, missing}

    if short == %{}, do: :fits, else: {:short, short}
  end

  @spec demote([map()]) :: [map()]
  def demote(cands) do
    {short, rest} = Enum.split_with(cands, &match?(%{fit: {:short, _}}, &1))
    rest ++ short
  end

  @spec render(needs(), [String.t()] | nil) :: String.t() | nil
  def render(nil, nil), do: nil

  def render(needs, gives),
    do: [render_needs(needs), render_gives(gives)] |> Enum.reject(&is_nil/1) |> Enum.join(" → ")

  @spec render_short(%{String.t() => pos_integer()}) :: String.t()
  def render_short(short), do: "short of " <> counts(short, "more ")

  defp render_needs(nil), do: nil
  defp render_needs(n) when n == %{}, do: "needs no input"
  defp render_needs(n), do: "needs " <> counts(n, "")

  defp render_gives(nil), do: nil
  defp render_gives([]), do: nil
  defp render_gives(gs), do: "gives " <> Enum.join(gs, ", ")

  defp counts(m, prefix) do
    m
    |> Enum.sort_by(fn {k, n} -> {-n, k} end)
    |> Enum.map_join(" + ", fn {k, n} -> "#{n} #{prefix}#{if n == 1, do: k, else: k <> "s"}" end)
  end

  defp merge([]), do: nil

  defp merge(pairs),
    do: Enum.reduce(pairs, %{}, fn {k, n}, acc -> Map.update(acc, k, n, &(&1 + n)) end)

  defp count(n) when is_integer(n) and n >= 0, do: n

  defp count(n) when is_binary(n) do
    case Integer.parse(n) do
      {i, ""} when i >= 0 -> i
      _ -> Map.get(@numbers, n)
    end
  end

  defp count(_), do: nil

  defp kind(k) do
    k = k |> to_string() |> String.downcase() |> String.trim()

    if String.length(k) > 3 and String.ends_with?(k, "s") and
         not String.ends_with?(k, ~w(ss us is as)),
       do: String.slice(k, 0..-2//1),
       else: k
  end
end
