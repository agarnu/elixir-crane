# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RecordContradiction do
  @moduledoc """
  Checks a job's final text for claims that contradict the tool-call tally in a past run's
  RECORD. RECORD texts come from observation turns or successful job_record tool results and
  are indexed by job id. Each record's SIGNALS line gives ok and failed call counts per tool.
  A sentence is flagged only when it says an image-like artifact was sent or delivered by a
  referenced job whose tally has no ok send_media call and no delegate calls. Negated, modal,
  reported, conditional, and question sentences are skipped. Errors during checking are
  recorded and yield no findings.

  - records_from_turns/1 and records_from_events/1 build the job-id index.
  - tally/1 parses call counts from one record.
  - check/3 returns findings for a text, ignoring references to the job's own id.
  """

  @image_noun ~S"(?:images?|pictures?|renders?|photos?|variants?|artworks?|illustrations?)"

  @pos_send Regex.compile!(
              ~S"\b(?:sent|delivered)\b[^.;:]{0,40}?\b" <> @image_noun <> ~S"\b",
              "i"
            )

  @negation ~r/\b(?:not|never|no|nothing|none|neither|nor|without|failed to|unable|didn't|did not|wasn't|weren't)\b/i
  @reported ~r/\b(?:claim\w*|said|says|stat(?:e|ed|es|ing)|report(?:s|ed)?|wrote|writes|according to|asserted|its (?:final|own|closing) (?:text|report|account|words)|ending (?:line |text )?(?:says|said|reads))\b/i
  @modal ~r/\b(?:would|could|should|might|may|attempt\w*|tried|trying|try|planned|intended|asked to|supposed to|expected to|was to)\b/i

  @job_id ~r/\bjob-\d+-[0-9a-f]{4,}\b/

  @type finding :: %{
          kind: :record_tally_refutes,
          tool: String.t(),
          about: String.t(),
          clause: String.t(),
          detail: String.t(),
          step: nil
        }

  @spec records_from_turns([map()]) :: %{optional(String.t()) => String.t()}
  def records_from_turns(turns) when is_list(turns) do
    turns
    |> Enum.filter(&(Map.get(&1, :role) == "observation"))
    |> Enum.flat_map(fn t -> record_text(Map.get(t, :content)) end)
    |> index()
  end

  def records_from_turns(_), do: %{}

  @spec records_from_events([map()]) :: %{optional(String.t()) => String.t()}
  def records_from_events(events) when is_list(events) do
    events
    |> Enum.filter(&(ev_type(&1) == "tool_result"))
    |> Enum.map(&ev_payload/1)
    |> Enum.filter(&(get(&1, :ok) == true and to_string(get(&1, :tool)) == "job_record"))
    |> Enum.flat_map(&record_text(%{value: get(&1, :value)}))
    |> index()
  end

  def records_from_events(_), do: %{}

  defp record_text(%{} = c) do
    v = Map.get(c, :value) || Map.get(c, "value")

    case v do
      %{} -> [Map.get(v, "record") || Map.get(v, :record)]
      s when is_binary(s) -> [s |> String.replace("\\n", "\n") |> String.replace("\\\"", "\"")]
      _ -> []
    end
    |> Enum.filter(&(is_binary(&1) and String.contains?(&1, "RECORD of a PAST run")))
  end

  defp record_text(s) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, %{} = m} -> record_text(%{value: m["value"]})
      _ -> []
    end
  end

  defp record_text(_), do: []

  defp index(texts) do
    Enum.reduce(texts, %{}, fn text, acc ->
      case Regex.run(~r/\bJOB (job-\d+-[0-9a-f]+)/, text) do
        [_, id] -> Map.update(acc, id, text, &(&1 <> "\n" <> text))
        _ -> acc
      end
    end)
  end

  @spec tally(String.t()) :: map()
  def tally(record) when is_binary(record) do
    sig =
      case Regex.run(~r/^SIGNALS\b[^\n]*/m, record) do
        [line] -> line
        _ -> ""
      end

    %{
      ok: counts(sig, ~r/ok calls: ([^;\n]*)/, false),
      failed: counts(sig, ~r/failed calls: ([^;\n]*)/, true),
      signals?: sig != "",
      ok_known?: String.contains?(sig, "ok calls:") or not Regex.match?(~r/\n\d+→/, record),
      truncated:
        String.contains?(record, "truncated: true") or
          String.contains?(record, "\"truncated\":true")
    }
  end

  defp counts(sig, re, failed?) do
    case Regex.run(re, sig) do
      [_, "none" <> _] ->
        %{}

      [_, list] ->
        Regex.scan(~r/([a-z_][a-z0-9_]*)(?:\/[a-z_]+)? (\d+)/, list)
        |> Enum.reduce(%{}, fn [_, tool, n], acc ->
          Map.update(acc, tool, String.to_integer(n), &(&1 + String.to_integer(n)))
        end)
        |> then(fn m -> if failed?, do: m, else: m end)

      _ ->
        %{}
    end
  end

  @spec check(String.t() | nil, map(), String.t() | nil) :: [finding()]
  def check(text, records, own_job_id \\ nil)

  def check(text, records, own_job_id)
      when is_binary(text) and is_map(records) and map_size(records) > 0 do
    text
    |> sentences()
    |> Enum.flat_map(fn {sentence, about} ->
      about = if about == own_job_id, do: nil, else: about

      case about && Map.get(records, about) do
        rec when is_binary(rec) -> judge(sentence, about, rec)
        _ -> []
      end
    end)
    |> Enum.uniq_by(&{&1.kind, &1.about})
  rescue
    e ->
      Crane.FailSoft.record("record_contradiction.check", e)
      []
  end

  def check(_, _, _), do: []

  defp sentences(text) do
    text
    |> String.split(~r/\n\s*\n/)
    |> Enum.flat_map(fn para ->
      para
      |> String.split(~r/(?<=[.!?])\s+(?=[A-Z(\-*•])|\n\s*[-*•]\s+|\n(?=\d+[.)]\s)/)
      |> Enum.map_reduce(nil, fn s, prev ->
        case Regex.run(@job_id, s) do
          [id] -> {{s, id}, id}
          _ -> {{s, prev}, prev}
        end
      end)
      |> elem(0)
    end)
  end

  defp judge(sentence, about, rec) do
    if String.ends_with?(String.trim(sentence), "?") or Regex.match?(~r/\bif\b/i, sentence) do
      []
    else
      tally_rule(sentence, about, rec)
    end
  end

  defp tally_rule(sentence, about, rec) do
    t = tally(rec)

    cond do
      not t.signals? ->
        []

      t.ok_known? and not t.truncated and Map.get(t.ok, "delegate", 0) == 0 ->
        sentence
        |> clauses()
        |> Enum.filter(&(String.contains?(&1, about) and subject_first?(&1, about)))
        |> Enum.reject(
          &(Regex.match?(@negation, &1) or Regex.match?(@modal, &1) or Regex.match?(@reported, &1))
        )
        |> Enum.flat_map(fn clause ->
          cond do
            Regex.match?(@pos_send, clause) and Map.get(t.ok, "send_media", 0) == 0 ->
              [positive(about, clause, "send_media", "no ok send_media call")]

            true ->
              []
          end
        end)
        |> Enum.take(1)

      true ->
        []
    end
  end

  defp positive(about, sentence, tool, what) do
    %{
      kind: :record_tally_refutes,
      tool: tool,
      about: about,
      step: nil,
      clause: clip(sentence),
      detail:
        "#{about}'s record, as read in this job, counts #{what} and no delegate that could have made it"
    }
  end

  defp clauses(sentence),
    do:
      String.split(sentence, ~r/[,;]\s+(?![^()]*\))|\s+(?:but|although|though|while|whereas)\s+/i)

  defp subject_first?(sentence, about) do
    case {:binary.match(sentence, about),
          Regex.run(~r/\b(?:generated|rendered|produced|created|sent|delivered)\b/i, sentence,
            return: :index
          )} do
      {{i, _}, [{j, _}]} -> i < j
      _ -> false
    end
  end

  defp clip(s) do
    s = s |> String.replace(~r/\s+/, " ") |> String.trim()
    if String.length(s) > 240, do: String.slice(s, 0, 239) <> "…", else: s
  end

  defp ev_type(%{type: t}), do: t
  defp ev_type(%{"type" => t}), do: t
  defp ev_type(_), do: nil
  defp ev_payload(%{payload: p}), do: p || %{}
  defp ev_payload(%{"payload" => p}), do: p || %{}
  defp ev_payload(_), do: %{}
  defp get(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp get(_, _), do: nil
end
