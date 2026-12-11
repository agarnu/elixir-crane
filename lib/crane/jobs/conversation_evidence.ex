# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ConversationEvidence do
  @moduledoc """
  Extracts ranking evidence from the recent-conversation section of a job's goal text and
  checks ranking claims in a clause against that evidence. The transcript is read only up to
  the original-message marker, and only when the recent-conversation header is present. Each
  system line is split into items made of a file name and a quoted caption, and captions
  containing a rank-of-total phrase become units tagged with a label, either an arm letter or
  a hyphenated identifier. Claims in a clause are bound to labels by position and compared
  with the most recent group of units for that label. Parse failures are recorded through the
  fail-soft recorder and yield empty results.
  - units/1 parses a goal string into unit maps
  - rank_claims/2 extracts label-to-rank claims from a clause
  - check/2 returns supported with a conversation timestamp, unsupported with mismatch
    details, or none
  """

  @label_re ~r/\b[Aa]rm\s+([A-Z0-9])\b|\b([a-z][a-z0-9]*-\d{3,})\b/
  @line_re ~r/^\[(\d\d:\d\d)\] system: (.*)$/m
  @item_split_re ~r/\s(?=\d{1,2}\. \S+ ")/
  @item_re ~r/\A(?:\d{1,2}\. )?(\S+) "(.*)"/s
  @caption_rank_re ~r/\brank\s+(\d{1,3})\s+of\s+(\d{1,3})\b/i
  @caption_stem_re ~r/\A([a-z][a-z0-9]*-\d{3,})\b/
  @rank_word_re ~r/\b(?:rank(?:ed|s|ing)?|placed?)\s+#?(\d{1,2})(?!\w|\.\d)((?:\s*(?:,|and|&)\s*#?\d{1,2}(?!\w|\.\d))*)(?:\s+(?:of|out of)\s+(\d{1,3})(?!\w|\.\d))?/i
  @ordinal_re ~r/\b(\d{1,2})(?:st|nd|rd|th)\b((?:\s*(?:,|and|&)\s*\d{1,2}(?:st|nd|rd|th)\b)*)(?:\s+(?:of|out of)\s+(\d{1,3})(?!\w|\.\d))?/i
  @ranking_vocab_re ~r/\b(?:rank(?:ed|s|ing)?|placed?|came|finished|scored|ended)\b/i

  @type unit :: %{
          at: String.t(),
          group: non_neg_integer(),
          file: String.t(),
          labels: [String.t()],
          rank: pos_integer(),
          of: pos_integer()
        }

  @spec units(String.t() | term()) :: [unit()]
  def units(goal) when is_binary(goal) do
    transcript = goal |> String.split("[Original message]", parts: 2) |> hd()

    if String.contains?(transcript, "RECENT CONVERSATION") do
      @line_re
      |> Regex.scan(transcript)
      |> Enum.with_index()
      |> Enum.flat_map(fn {[_, at, body], group} -> line_units(body, at, group) end)
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_evidence.units", e)
      []
  end

  def units(_), do: []

  defp line_units(body, at, group) do
    items = body |> String.replace(~r/\A\[[^\]]*\]\s*/, "") |> String.split(@item_split_re)

    Enum.flat_map(items, fn item ->
      with [_, file, caption] <- Regex.run(@item_re, String.trim(item)),
           [_ | _] = ranks <- Regex.scan(@caption_rank_re, caption),
           [_, r, t] = List.last(ranks),
           [_ | _] = labels <- caption_labels(caption) do
        [
          %{
            at: at,
            group: group,
            file: file,
            labels: labels,
            rank: String.to_integer(r),
            of: String.to_integer(t)
          }
        ]
      else
        _ -> []
      end
    end)
  end

  defp caption_labels(caption) do
    stem =
      case Regex.run(@caption_stem_re, caption),
        do: (
          [_, s] -> [s]
          _ -> []
        )

    arm =
      case Regex.run(~r/\b[Aa]rm\s+([A-Z0-9])\b/, caption) do
        [_, x] -> ["arm " <> String.downcase(x)]
        _ -> []
      end

    stem ++ arm
  end

  @spec rank_claims(String.t(), [unit()]) :: [
          %{label: String.t(), ranks: MapSet.t(), of: pos_integer() | nil}
        ]
  def rank_claims(clause, units) when is_binary(clause) and is_list(units) and units != [] do
    known = units |> Enum.flat_map(& &1.labels) |> MapSet.new()

    labels =
      @label_re
      |> Regex.scan(clause, return: :index)
      |> Enum.map(fn [{pos, _} | groups] -> {pos, label_at(clause, groups)} end)
      |> Enum.filter(fn {_, l} -> l in known end)

    ranks = rank_phrases(clause)

    if labels == [] or ranks == [] do
      []
    else
      ranks
      |> Enum.map(fn {pos, rs, of} -> {bind(pos, labels), rs, of} end)
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {label, rows} ->
        %{
          label: label,
          ranks: rows |> Enum.flat_map(&elem(&1, 1)) |> MapSet.new(),
          of: rows |> Enum.map(&elem(&1, 2)) |> Enum.find(&(&1 != nil))
        }
      end)
    end
  rescue
    e ->
      Crane.FailSoft.record("conversation_evidence.rank_claims", e)
      []
  end

  def rank_claims(_, _), do: []

  defp label_at(clause, groups) do
    case groups do
      [{s, l} | _] when s >= 0 and l > 0 -> "arm " <> String.downcase(binary_part(clause, s, l))
      [_, {s, l}] when s >= 0 and l > 0 -> binary_part(clause, s, l)
      _ -> nil
    end
  end

  defp rank_phrases(clause) do
    worded = phrases(@rank_word_re, clause)

    ordinal =
      if Regex.match?(@ranking_vocab_re, clause), do: phrases(@ordinal_re, clause), else: []

    worded ++
      Enum.reject(ordinal, fn {p, _, _} ->
        Enum.any?(worded, fn {q, _, _} -> abs(p - q) < 10 end)
      end)
  end

  defp phrases(re, clause) do
    re
    |> Regex.scan(clause, return: :index)
    |> Enum.map(fn [{pos, _}, first, more | of] ->
      nums = [
        slice(clause, first) | Regex.scan(~r/\d{1,2}/, slice(clause, more)) |> List.flatten()
      ]

      total =
        case of,
          do: (
            [{s, l}] when s >= 0 -> String.to_integer(binary_part(clause, s, l))
            _ -> nil
          )

      {pos, Enum.map(nums, &String.to_integer/1), total}
    end)
  end

  defp slice(_clause, {s, _}) when s < 0, do: ""
  defp slice(clause, {s, l}), do: binary_part(clause, s, l)

  defp bind(pos, labels) do
    case labels |> Enum.filter(fn {p, _} -> p <= pos end) |> List.last() do
      {_, label} -> label
      nil -> labels |> hd() |> elem(1)
    end
  end

  @spec check(String.t(), [unit()]) :: {:supported, String.t()} | {:unsupported, [map()]} | :none
  def check(clause, units) when is_binary(clause) and is_list(units) do
    case rank_claims(clause, units) do
      [] ->
        :none

      claims ->
        results = Enum.map(claims, &judge(&1, units))

        case Enum.reject(results, &match?({:ok, _}, &1)) do
          [] ->
            at = results |> Enum.map(fn {:ok, at} -> at end) |> Enum.max()
            {:supported, "conversation [#{at}]"}

          bad ->
            {:unsupported, Enum.map(bad, fn {:no, detail} -> detail end)}
        end
    end
  rescue
    _ -> :none
  end

  def check(_, _), do: :none

  defp judge(%{label: label, ranks: claimed, of: of}, units) do
    named = Enum.filter(units, &(label in &1.labels))
    latest = named |> Enum.map(& &1.group) |> Enum.max()
    group = Enum.filter(named, &(&1.group == latest))
    record = group |> Enum.map(& &1.rank) |> MapSet.new()
    total = hd(group).of

    if MapSet.subset?(claimed, record) and (of == nil or of == total),
      do: {:ok, hd(group).at},
      else:
        {:no,
         %{
           label: label,
           claimed: Enum.sort(claimed),
           of: of,
           record: Enum.sort(record),
           record_of: total,
           at: hd(group).at
         }}
  end
end
