# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RequestBinding do
  @moduledoc """
  Checks whether a reply that claims an image request was delivered is crediting work done for
  a different, earlier request. It pairs recent user messages with the jobs that answered
  them, reads each job's start and end times from its record header, and flags a request whose
  own job made no effect-tool ok calls while an earlier-ending job made one (send_media or
  delegate). Replies that mention separate or earlier requests, or that are only conditional
  or questions, are not checked. Errors are recorded through the fail-soft reporter and
  produce no findings.
  - request_turns/1 pairs user messages with the assistant job that followed them, capped at
    16 turns.
  - check/4 takes reply text, job records, and turns, and returns a list of :request_misbound
    findings.
  - Clause text is clipped to 240 characters, asked-request excerpts to 600, and notes to 160.
  """

  alias Crane.Jobs.RecordContradiction

  @turn_cap 16
  @asked_clip 600
  @note_clip 160

  @effect_tools ~w(send_media delegate)
  @image_noun ~S"(?:images?|pictures?|renders?|photos?|variants?|artworks?|illustrations?)"
  @asks_for Regex.compile!(
              ~S"\b(?:make|generate|render|produce|create|draw|send)\b[^.?!\n]{0,60}?\b" <>
                @image_noun <> ~S"\b",
              "iu"
            )
  @credit [
    Regex.compile!(
      ~S"\b" <> @image_noun <> ~S"\b[^.;:]{0,60}?\b(?:delivered|sent|received)\b",
      "iu"
    ),
    Regex.compile!(~S"\b(?:delivered|sent)\b[^.;:]{0,40}?\b" <> @image_noun <> ~S"\b", "iu"),
    ~r/\b(?:request\w*|it|they)\b[^.;:]{0,40}?\b(?:fulfilled|satisfied|delivered)\b/iu,
    ~r/\bpartial(?:ly)?\s+fulfil\w*\b[^.;:]{0,20}?\brequest\b/iu
  ]

  @negated ~r/\b(?:not|never|no|none|neither|nor|without|failed|unable|didn't|did not|wasn't|weren't)\b/iu
  @separated ~r/\b(?:earlier|previous|prior|preceding|older|separate|different|other|another|unrelated|single-image)\b[^.;:]{0,30}?\b(?:request|ask|message|instruction|delivery|image|render)\b|\b\d{1,2}:\d{2}(?::\d{2})?Z?\s+(?:request|ask|message)\b|\bnot\s+(?:part\s+of|from|for)\s+(?:this|that|the)\b|\bpredat\w+\b|\bbefore\s+(?:the\s+(?:request|ask|message)|you\s+asked|that\s+(?:request|ask|message))\b|\b(?:none|neither|zero|0)\s+of\b/iu

  @header ~r/\bJOB (job-\d+-[0-9a-f]+), (\d{4}-\d{2}-\d{2}T[0-9:.]+Z) (?:→|->|\\u2192) (\d{4}-\d{2}-\d{2}T[0-9:.]+Z)/u

  @type finding :: %{
          kind: :request_misbound,
          tool: String.t(),
          about: String.t(),
          clause: String.t(),
          detail: String.t(),
          step: nil
        }

  @spec request_turns([map()]) :: [map()]
  def request_turns(rows) when is_list(rows) do
    rows
    |> Enum.reduce({[], nil}, fn
      %{"role" => "user", "text" => text}, {acc, _} ->
        {acc, text}

      %{"role" => "assistant", "job_id" => id} = row, {acc, asked}
      when is_binary(id) and id != "" and is_binary(asked) ->
        {[
           %{"job" => id, "at" => row["at"], "asked" => String.slice(asked, 0, @asked_clip)} | acc
         ], nil}

      %{"role" => "assistant"}, {acc, _} ->
        {acc, nil}

      _, state ->
        state
    end)
    |> elem(0)
    |> Enum.take(@turn_cap)
    |> Enum.reverse()
  end

  def request_turns(_), do: []

  @spec check(String.t() | nil, map(), [map()] | nil, String.t() | nil) :: [finding()]
  def check(text, records, request_turns, own_job_id \\ nil)

  def check(text, records, [_ | _] = turns, own_job_id)
      when is_binary(text) and is_map(records) and map_size(records) > 0 do
    with false <- Regex.match?(@separated, text),
         clause when is_binary(clause) <- credit_clause(text) do
      read = read_jobs(text, records, own_job_id)

      read
      |> requests(turns)
      |> Enum.find_value([], fn {r, turn} ->
        case delivering(read, r, turn, turns) do
          nil -> nil
          {d, d_turn} -> [finding(r, turn, d, d_turn, clause)]
        end
      end)
    else
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("request_binding.check", e)
      []
  end

  def check(_, _, _, _), do: []

  defp read_jobs(text, records, own_job_id) do
    down = String.downcase(text)

    records
    |> Enum.reject(fn {id, _} -> id == own_job_id end)
    |> Enum.filter(fn {id, _} -> String.contains?(down, short(id)) end)
    |> Enum.flat_map(fn {id, rec} ->
      case span(id, rec) do
        {from, to} -> [%{id: id, from: from, to: to, tally: RecordContradiction.tally(rec)}]
        nil -> []
      end
    end)
  end

  defp short(id),
    do: id |> String.split("-") |> Enum.take(2) |> Enum.join("-") |> String.downcase()

  defp span(id, rec) do
    @header
    |> Regex.scan(rec)
    |> Enum.find_value(fn
      [_, ^id, a, b] ->
        with {:ok, from, _} <- DateTime.from_iso8601(a),
             {:ok, to, _} <- DateTime.from_iso8601(b),
             do: {from, to},
             else: (_ -> nil)

      _ ->
        nil
    end)
  end

  defp requests(read, turns) do
    read
    |> Enum.flat_map(fn job ->
      turn = Enum.find(turns, &(&1["job"] == job.id))

      if turn && idle?(job.tally) && Regex.match?(@asks_for, to_string(turn["asked"])),
        do: [{job, turn}],
        else: []
    end)
    |> Enum.sort_by(fn {job, _} -> DateTime.to_unix(job.from) end, :desc)
  end

  defp idle?(%{ok_known?: true} = tally), do: effects(tally) == 0
  defp idle?(_), do: false

  defp effects(tally), do: @effect_tools |> Enum.map(&Map.get(tally.ok, &1, 0)) |> Enum.sum()

  defp delivering(read, r, r_turn, turns) do
    read
    |> Enum.filter(
      &(&1.id != r.id and effects(&1.tally) > 0 and DateTime.compare(&1.to, r.from) == :lt)
    )
    |> Enum.flat_map(fn d ->
      case owner(d, turns) do
        %{} = t when t != r_turn -> [{d, t}]
        _ -> []
      end
    end)
    |> Enum.sort_by(fn {d, _} -> -Map.get(d.tally.ok, "send_media", 0) end)
    |> List.first()
  end

  defp owner(d, turns) do
    Enum.find(turns, &(&1["job"] == d.id)) ||
      Enum.find(turns, fn t ->
        case DateTime.from_iso8601(to_string(t["at"])) do
          {:ok, at, _} -> DateTime.compare(at, d.from) != :lt
          _ -> false
        end
      end)
  end

  defp credit_clause(text) do
    text
    |> String.split(~r/(?<=[.!?])\s+|\n+/u)
    |> Enum.reject(&(String.ends_with?(String.trim(&1), "?") or Regex.match?(~r/\bif\b/iu, &1)))
    |> Enum.find(fn s ->
      Enum.any?(@credit, fn re ->
        case Regex.run(re, s) do
          [span | _] -> not Regex.match?(@negated, span)
          _ -> false
        end
      end)
    end)
  end

  defp finding(r, r_turn, d, d_turn, clause) do
    %{
      kind: :request_misbound,
      tool: Enum.find(@effect_tools, &(Map.get(d.tally.ok, &1, 0) > 0)),
      about: d.id,
      step: nil,
      clause: clip(clause, 240),
      detail:
        "#{d.id} ended at #{clock(d.to)}, before #{r.id} began at #{clock(r.from)}, so what it did was for an earlier message " <>
          "(#{inspect(clip(d_turn["asked"], @note_clip))}), not for the one #{r.id} answered (#{inspect(clip(r_turn["asked"], @note_clip))}), " <>
          "and #{r.id}'s record counts no ok call that would have produced anything"
    }
  end

  defp clock(%DateTime{} = t),
    do: t |> DateTime.truncate(:second) |> DateTime.to_iso8601() |> String.slice(11, 9)

  defp clip(s, n) do
    s = s |> to_string() |> String.replace(~r/\s+/u, " ") |> String.trim()
    if String.length(s) > n, do: "…" <> String.slice(s, -(n - 1), n - 1), else: s
  end
end
