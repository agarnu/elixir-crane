# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.Propose do
  @question_shown 160
  @blocker_shown 120
  @subject_shown 90
  @id_shown 40
  @proposal_kept 400
  @replay_window 10_000

  @moduledoc false

  require Logger

  alias Crane.EventLog
  alias Crane.Improvement.{CuriosityLoop, OpenProblems}

  @proposal_re ~r/^[ \t]*(?:[-*>]\s*)?\**PROPOSAL\**\s+\**(P\d+)\**\s*:\s*(\S[^\n]*)$/mi
  @why_re ~r/^[ \t]*(?:[-*>]\s*)?\**WHY\**\s*:\s*(\S[^\n]*)$/mi
  @none_re ~r/^[ \t]*(?:[-*>]\s*)?\**NONE\**\s*:\s*(\S[^\n]*)$/mi

  @preamble """
  Curiosity window — PROPOSE. Your own records list the open problems below. The keys P1…Pn are the ONLY subjects you may propose on. Choose exactly ONE whose next step you can name from the record: a read you would make (the tool and its argument) or the check that would decide it. You may read one record first. Reply in exactly this form and nothing else:
  PROPOSAL P<n>: <one sentence — the read or check that would decide it>
  WHY: <one line — what in that entry's text or blocker makes this the next move>
  If none of the listed entries can be advanced from here, reply with one line instead:
  NONE: <one sentence — why>
  A proposal on anything not listed is discarded without being read.
  """

  @type entry :: map()
  @type index :: [{String.t(), entry()}]

  @spec message(map()) :: {String.t(), index()}
  def message(%{entries: _} = r) do
    index =
      r
      |> OpenProblems.shown_across()
      |> Enum.with_index(1)
      |> Enum.map(fn {e, i} -> {"P#{i}", e} end)

    lines =
      Enum.map(index, fn {k, e} ->
        "#{k} [#{e.domain}] #{clip(e.subject, @subject_shown)} — #{clip(e.id, @id_shown)}: #{clip(e.question, @question_shown)} " <>
          "(#{blocker_text(e)}; tried #{length(List.wrap(e[:tried]))}#{proposed_before(e)})"
      end)

    unavailable = for u <- Map.get(r, :unavailable, []), do: "(not read: #{u})"

    text =
      [String.trim_trailing(@preamble), Enum.join(lines, "\n")]
      |> Kernel.++(unavailable)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n\n")

    {text, index}
  end

  @spec parse(String.t() | nil, index()) :: map()
  def parse(nil, index), do: parse("", index)

  def parse(text, index) when is_binary(text) and is_list(index) do
    keys = Map.new(index)

    found =
      @proposal_re
      |> Regex.scan(text)
      |> Enum.map(fn [_, k, t] -> {String.upcase(k), String.trim(t)} end)

    {listed, off_list} = Enum.split_with(found, fn {k, _} -> Map.has_key?(keys, k) end)

    why =
      case Regex.run(@why_re, text) do
        [_, w] -> String.trim(w)
        _ -> nil
      end

    none =
      case Regex.run(@none_re, text) do
        [_, n] -> String.trim(n)
        _ -> nil
      end

    proposals =
      listed
      |> Enum.uniq_by(&elem(&1, 0))
      |> Enum.map(fn {k, t} -> %{key: k, entry: Map.fetch!(keys, k), text: t, why: why} end)

    off_list_keys = off_list |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    %{
      proposals: proposals,
      off_list: off_list_keys,
      none: none,
      zero: proposals == [] and off_list_keys == [] and is_nil(none),
      listed: length(index)
    }
  end

  @spec record(map(), keyword()) :: map()
  def record(%{proposals: proposals} = parsed, opts \\ []) do
    job_id = Keyword.get(opts, :job_id)
    conv = Keyword.get(opts, :conversation_id)
    date = Keyword.get(opts, :date, Date.to_iso8601(Date.utc_today()))
    append = Keyword.get(opts, :append, &EventLog.append/3)

    topics_fn =
      Keyword.get(opts, :topics, fn ->
        CuriosityLoop.stream()
        |> EventLog.recent(@replay_window)
        |> CuriosityLoop.reconstruct_topics()
      end)

    topics =
      if Enum.any?(proposals, &(&1.entry.domain == "curiosity")), do: topics_fn.(), else: %{}

    results = Enum.map(proposals, &write_one(&1, topics, job_id, date, append))
    pick = fn tag -> for {^tag, k} <- results, do: k end

    row = %{
      "job_id" => job_id,
      "conversation_id" => conv,
      "date" => date,
      "listed" => Map.get(parsed, :listed, 0),
      "proposals" =>
        Enum.map(proposals, fn p ->
          %{
            "key" => p.key,
            "domain" => p.entry.domain,
            "subject" => to_string(p.entry.subject),
            "id" => to_string(p.entry.id),
            "topic_id" => p.entry[:topic_id],
            "text" => clip(p.text, @proposal_kept),
            "why" => p.why && clip(p.why, @proposal_kept)
          }
        end),
      "written" => pick.(:written),
      "repeated" => pick.(:repeated),
      "unwritten" => pick.(:unwritten),
      "missing" => pick.(:missing),
      "off_list" => Map.get(parsed, :off_list, []),
      "none" => parsed[:none],
      "zero" => Map.get(parsed, :zero, false),
      "not_run" => parsed[:not_run],
      "at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    append.(CuriosityLoop.stream(), "propose_cycle", row)

    Map.merge(parsed, %{
      written: row["written"],
      repeated: row["repeated"],
      unwritten: row["unwritten"],
      missing: row["missing"],
      row: row
    })
  end

  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    surface = Keyword.get(opts, :surface, fn -> OpenProblems.across() end).()
    {text, index} = message(surface)
    date = Date.to_iso8601(Date.utc_today())
    conv = Keyword.get(opts, :conversation_id, "propose-#{date}")

    if index == [] do
      Logger.info("[propose] nothing listed on the open-problems surface; no PROPOSE sent")
      %{listed: 0, skipped: :nothing_listed, message: text}
    else
      intake =
        Keyword.get(opts, :intake, fn payload -> Crane.Channels.Intake.process(payload, []) end)

      payload = %{
        channel: "engineer",
        sender_id: "engineer",
        actor_id: "engineer",
        text: text,
        attachments: [],
        attribution: %{role: :human_interface, channel: "engineer"},
        conversation_id: conv,
        routing_profile: :stronger
      }

      reply =
        case intake.(payload) do
          {:ok, replies} -> replies |> Enum.filter(&is_binary/1) |> Enum.join("\n\n")
          _ -> ""
        end

      job_id = Keyword.get(opts, :job_id_fn, fn -> last_job_id("engineer", conv) end).()
      parsed = reply |> parse(index) |> not_run(job_id, opts)

      out =
        record(
          parsed,
          Keyword.merge(
            [job_id: job_id, conversation_id: conv, date: date],
            Keyword.take(opts, [:topics, :append])
          )
        )

      Logger.info(
        "[propose] #{conv} #{job_id || "(no job id)"}: listed=#{out.listed} proposals=#{length(out.proposals)} " <>
          "written=#{inspect(out.written)} repeated=#{inspect(out.repeated)} unwritten=#{inspect(out.unwritten)} " <>
          "off_list=#{inspect(out.off_list)} none=#{inspect(out.none != nil)} zero=#{out.zero}"
      )

      Map.merge(out, %{message: text, reply: reply, job_id: job_id})
    end
  end

  defp not_run(%{zero: true} = parsed, job_id, opts) when is_binary(job_id) do
    case Keyword.get(opts, :halt_fn, &Crane.Jobs.Ending.halt_of/1).(job_id) do
      nil -> parsed
      halt -> Map.merge(parsed, %{zero: false, not_run: Crane.Jobs.Ending.describe(halt)})
    end
  end

  defp not_run(parsed, _job_id, _opts), do: parsed

  @spec summary(map()) :: String.t()
  def summary(%{"listed" => l} = row) do
    "#{row["date"]} #{row["job_id"] || "-"}: listed #{l}, proposals #{length(List.wrap(row["proposals"]))}, " <>
      "written #{inspect(row["written"])}, repeated #{inspect(row["repeated"])}, unwritten #{inspect(row["unwritten"])}, " <>
      "off_list #{inspect(row["off_list"])}, none #{inspect(row["none"] != nil)}, zero #{row["zero"]}"
  end

  @spec repeats?(String.t(), String.t()) :: boolean()
  def repeats?(claim_text, proposal) when is_binary(claim_text) and is_binary(proposal) do
    new = normalise(proposal)

    claim_text
    |> String.split("|| crane proposal ")
    |> Enum.drop(1)
    |> Enum.map(fn seg ->
      seg
      |> String.split(": ", parts: 2)
      |> List.last()
      |> String.split(" || ")
      |> List.first()
      |> normalise()
    end)
    |> Enum.any?(fn old ->
      old != "" and new != "" and
        (old == new or String.contains?(old, new) or String.contains?(new, old))
    end)
  end

  def repeats?(_, _), do: false

  defp write_one(
         %{key: k, text: text, entry: %{domain: "curiosity", topic_id: tid, id: cid}},
         topics,
         job_id,
         date,
         append
       ) do
    with %{"sub_claims" => claims} = t when is_list(claims) <- Map.get(topics, tid),
         %{} = claim <- Enum.find(claims, &(&1["id"] == cid)) do
      if repeats?(claim["text"] || "", text) do
        {:repeated, k}
      else
        note =
          "crane proposal #{date}#{if job_id, do: " (#{job_id})", else: ""}: #{clip(text, @proposal_kept)}"

        new_claims =
          Enum.map(claims, fn c ->
            if c["id"] == cid,
              do:
                c
                |> Map.put("text", (c["text"] || "") <> " || " <> note)
                |> Map.put("status", "open"),
              else: c
          end)

        append.(CuriosityLoop.stream(), "topic_updated", %{
          "topic_id" => tid,
          "reason" =>
            "PROPOSAL by crane #{date}: #{k} #{t["title"] |> to_string() |> clip(80)} (#{job_id || "no job id"})",
          "changes" => %{"sub_claims" => new_claims}
        })

        {:written, k}
      end
    else
      _ -> {:missing, k}
    end
  end

  defp write_one(%{key: k}, _topics, _job_id, _date, _append), do: {:unwritten, k}

  defp blocker_text(%{blocker: nil}), do: "no record of what would decide it"

  defp blocker_text(%{blocker: b}) when is_binary(b),
    do: "would be decided by: " <> clip(b, @blocker_shown)

  defp blocker_text(_), do: "no record of what would decide it"

  defp proposed_before(%{domain: "curiosity", question: q}) when is_binary(q) do
    case length(String.split(q, "|| crane proposal ")) - 1 do
      0 -> ""
      n -> "; proposed before: #{n}"
    end
  end

  defp proposed_before(_), do: ""

  defp last_job_id(channel, conv) do
    channel
    |> Crane.Channels.ConversationHistory.turns(conv)
    |> Enum.reverse()
    |> Enum.find_value(fn t -> t["role"] == "assistant" && t["job_id"] end)
  rescue
    _ -> nil
  end

  defp normalise(s) do
    s
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9]+/u, " ")
    |> String.trim()
  end

  defp clip(nil, _), do: ""
  defp clip(s, n) when is_binary(s) and byte_size(s) > n, do: String.slice(s, 0, n) <> "…"
  defp clip(s, _) when is_binary(s), do: s
  defp clip(other, n), do: other |> to_string() |> clip(n)
end
