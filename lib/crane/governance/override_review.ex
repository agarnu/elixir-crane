# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.OverrideReview do
  @moduledoc """
  Periodic review of governance overrides, where an authority forced the outcome of a pipeline
  vote. It reads the pipeline and auditor docket event streams, classifies each override, and
  checks whether it was docketed, reviewed, warranted, or made by the audit committee itself.
  Overrides that displace a vote and carry a finding are raised as board items, de-duplicated
  by source id. Each run appends a summary row to its own governance stream, and the module
  does not change pipeline state.

  - tick/1: runs the review only when the stored cadence marker says it is due.
  - run/1: reads the streams, emits the summary, and raises board items for flagged overrides.
  - review/3: pure computation of the summary and verdict (flag, quiet, or confirmed) from the
    given rows.
  - row_class/1: classifies an override payload as reversal, open, or aftermath.
  - board_attrs/1: builds the board item attributes for one flagged override.
  """

  require Logger

  alias Crane.EventLog
  alias Crane.Governance.ReviewCadence
  alias Crane.Mandate.AuthorityClass

  @stream "governance:override-review"
  @marker "override_review_ran"
  @interval_s 7 * 86_400
  @unreviewed_after_s 2 * 86_400
  @pipeline_stream "governance:pipeline"
  @docket_stream "auditor:docket"
  @pipeline_read 3_000
  @docket_read 2_000

  def stream, do: @stream
  def marker, do: @marker
  def interval_s, do: Application.get_env(:crane, :override_review_interval_s, @interval_s)

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    case ReviewCadence.due(@stream, @marker, interval_s(), Keyword.take(opts, [:now, :fetch])) do
      {:due, last} ->
        row = run(Keyword.put_new(opts, :since, last))
        %{examined: row.overrides, ran: true, verdict: row.verdict, flagged: length(row.flagged)}

      {:not_due, last} ->
        %{examined: 0, ran: false, last: DateTime.to_iso8601(last)}

      {:unreadable, reason} ->
        %{
          examined: 0,
          ran: false,
          error: "the review's own stream could not be read: " <> inspect(reason, limit: 5)
        }
    end
  rescue
    e ->
      Crane.FailSoft.record("override_review.tick", e)
      %{examined: 0, ran: false, error: Exception.message(e)}
  end

  @spec run(keyword()) :: map()
  def run(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = Keyword.get(opts, :since) || DateTime.add(now, -interval_s(), :second)
    fetch = Keyword.get(opts, :fetch, &EventLog.fetch/2)

    {pipeline_rows, capped_p} = read(fetch, @pipeline_stream, @pipeline_read)
    {docket_rows, capped_d} = read(fetch, @docket_stream, @docket_read)

    row =
      review(pipeline_rows, docket_rows, since: since, now: now)
      |> Map.put(
        :read_capped,
        Enum.reject(
          [capped_p && @pipeline_stream, capped_d && @docket_stream],
          &(&1 in [nil, false])
        )
      )

    emit(opts, row)
    Enum.each(row.flagged, &raise_item(&1, opts))
    row
  end

  @spec review([map()], [map()], keyword()) :: map()
  def review(pipeline_rows, docket_rows, opts) do
    now = Keyword.fetch!(opts, :now)
    since = Keyword.fetch!(opts, :since)
    known = fn row -> match?(%DateTime{}, row[:at]) and DateTime.compare(row.at, now) != :gt end
    in_period = fn row -> known.(row) and DateTime.compare(row.at, since) != :lt end

    overrides = for %{type: "pipeline_overridden"} = r <- pipeline_rows, known.(r), do: r
    period = Enum.filter(overrides, in_period)
    docket = docket_index(docket_rows)

    reversals =
      for %{type: "pipeline_override_reversed", payload: p} = r <- pipeline_rows,
          known.(r),
          reduce: %{} do
        acc -> Map.update(acc, p["id"], [r], &[r | &1])
      end

    acts = Enum.map(period, &act(&1, docket, now, Map.get(reversals, &1.payload["id"], [])))
    displacing = Enum.filter(acts, &(&1.class in ["reversal", "preemption"]))
    flagged = Enum.filter(displacing, &(&1.findings != []))

    lapsed =
      for %{type: "pipeline_lapsed", payload: p} = r <- pipeline_rows,
          in_period.(r),
          to_string(p["previous_status"]) == "passed" do
        %{pipeline: p["id"], by: text(p["by"]), reason: clip(p["reason"]), at: iso(r.at)}
      end

    contemplated =
      for %{type: "override_contemplated", payload: p} = r <- pipeline_rows, in_period.(r) do
        %{pipeline: p["id"], authority: text(p["authority"]), class: p["class"], at: iso(r.at)}
      end

    %{
      since: iso(since),
      until: iso(now),
      overrides: length(period),
      classes: Enum.frequencies_by(acts, & &1.class),
      displacing: displacing,
      flagged: flagged,
      lapsed_passed: lapsed,
      contemplated: contemplated,
      contemplated_not_made:
        Enum.count(contemplated, fn c -> not Enum.any?(acts, &(&1.pipeline == c.pipeline)) end),
      restored: for(a <- acts, a.restored != nil, do: Map.put(a.restored, :pipeline, a.pipeline)),
      lifetime: %{
        overrides: length(overrides),
        reversals: Enum.count(overrides, &(row_class(&1.payload) == "reversal")),
        last_override:
          overrides
          |> Enum.map(& &1.at)
          |> Enum.filter(&match?(%DateTime{}, &1))
          |> Enum.max(DateTime, fn -> nil end)
          |> iso()
      },
      verdict:
        cond do
          flagged != [] -> "flag"
          period == [] -> "quiet"
          true -> "confirmed"
        end
    }
  end

  @spec row_class(map()) :: String.t()
  def row_class(%{"class" => c}) when is_binary(c), do: c

  def row_class(payload) do
    case to_string(get_in(payload, ["previous", "status"])) do
      s when s in ["passed", "rejected"] -> "reversal"
      "open" -> "open (legacy)"
      _ -> "aftermath"
    end
  end

  defp act(%{payload: p, at: at}, docket, now, reversals) do
    class = row_class(p)
    external? = AuthorityClass.external_record?(p)
    item = Map.get(docket, p["id"])
    warrant = p["warrant"] || %{}
    committee? = Crane.Auditor.Hooks.committee_act?(p)

    restored =
      reversals
      |> Enum.filter(&(match?(%DateTime{}, &1[:at]) and DateTime.compare(&1.at, at) != :lt))
      |> Enum.max_by(& &1.at, DateTime, fn -> nil end)
      |> case do
        nil -> nil
        r -> %{by: text(r.payload["by"]), at: iso(r.at), reason: clip(r.payload["reason"])}
      end

    findings =
      cond do
        external? or class not in ["reversal", "preemption"] ->
          []

        restored != nil ->
          []

        committee? ->
          ["committee" | if(warrant["status"] == "absent", do: ["unwarranted"], else: [])]

        true ->
          [
            cond do
              is_nil(item) ->
                "undocketed"

              item.status == "pending" and DateTime.diff(now, at) >= @unreviewed_after_s ->
                "unreviewed"

              item.status == "corrected" ->
                "corrected"

              true ->
                nil
            end,
            if(warrant["status"] == "absent", do: "unwarranted")
          ]
          |> Enum.reject(&is_nil/1)
      end

    %{
      pipeline: p["id"],
      at: iso(at),
      class: class,
      authority: text(p["authority"]),
      attestation: AuthorityClass.label(p),
      external: external?,
      reason: clip(p["reason"]),
      forced_outcome: clip(p["forced_outcome"]),
      previous: previous(p["previous"]),
      standing: p["standing"],
      warrant: warrant["status"] || "not recorded",
      warrant_missing: warrant["missing"] || [],
      docket: item && %{id: item.id, status: item.status, session: item.session},
      restored: restored,
      findings: findings
    }
  end

  defp previous(%{} = prev),
    do: %{
      "status" => prev["status"] && to_string(prev["status"]),
      "outcome" => clip(prev["outcome"])
    }

  defp previous(_), do: %{}

  defp docket_index(rows) do
    resolved =
      for %{type: "docket_item_resolved", payload: p} <- rows, into: %{} do
        {p["id"], %{status: to_string(p["status"]), session: p["session"]}}
      end

    for %{type: "docket_item", payload: p} <- rows,
        to_string(p["kind"]) == "override",
        reduce: %{} do
      acc ->
        pipeline = get_in(p, ["payload", "id"])
        res = Map.get(resolved, p["id"], %{status: "pending", session: nil})
        if is_binary(pipeline), do: Map.put(acc, pipeline, Map.put(res, :id, p["id"])), else: acc
    end
  end

  defp emit(opts, row) do
    emitter = Keyword.get(opts, :emitter, &EventLog.append/3)
    emitter.(@stream, @marker, row)
  rescue
    e -> Crane.FailSoft.record("override_review.emit", e)
  end

  def source_id(act),
    do: "override-review:#{act.pipeline}:" <> Enum.join(Enum.sort(act.findings), ",")

  @spec board_attrs(map()) :: map()
  def board_attrs(act) do
    %{
      "title" =>
        "Weekly override review: the override of #{act.pipeline} #{title_words(act.findings)}",
      "status" => "pending",
      "priority" => "high",
      "addressee" => Crane.Principals.responsible(),
      "kind" => "fyi",
      "from" => "system:override_review",
      "source_id" => source_id(act),
      "context" =>
        "On #{act.at}, #{act.authority} forced the outcome of governance pipeline #{act.pipeline}. " <>
          who(act) <>
          " " <>
          was(act) <>
          " The outcome it was forced to: #{quoted(act.forced_outcome)}. The reason given at the time: #{quoted(act.reason)}.\n" <>
          "The weekly review of overrides found:\n" <>
          Enum.map_join(act.findings, "\n", &("  - " <> explain(&1, act))) <>
          "\nNothing is blocked, and this review itself changed nothing: the forced outcome is still what the " <>
          "pipeline's record shows. What is owed is one look, by you. It is high priority because overrides of a " <>
          "vote are rare and this one's review is not in order.",
      "next_step" =>
        "1. Read what was overridden: `pipeline_read` with pipeline #{act.pipeline} shows the question, every position " <>
          "and the override. " <>
          "2. " <>
          step_two(act.findings) <>
          " 3. " <>
          step_three(act.findings)
    }
  end

  defp step_three(findings) do
    real =
      "report what you found to the operator, then close this item. Whether the vote is restored, and " <>
        "whether the committee should look at it, are the operator's decisions or a new vote's. They are not yours."

    if "corrected" in findings or "committee" in findings do
      "Then " <> real
    else
      "Then one of two endings. If the record shows it was a test or an exercise (its own stated reason says so, " <>
        "or its voters are test names and not real actors), write that on this item and close it. " <>
        "If it was a real override, " <> real
    end
  end

  defp title_words(findings) do
    findings
    |> Enum.map(fn
      "undocketed" -> "was never put before the auditors"
      "unreviewed" -> "is still waiting for its audit review"
      "corrected" -> "was ruled wrong by the auditors and has not been undone"
      "unwarranted" -> "was made without a warrant"
      "committee" -> "was made by the audit committee itself"
      other -> to_string(other)
    end)
    |> Enum.join("; ")
  end

  defp who(%{attestation: "unstamped"}),
    do:
      "The record is older than the stamp that says whether an act came from inside the system or from outside it, so it does not say which this was."

  defp who(%{attestation: label}), do: "The record marks the act as: #{label}."

  defp was(%{class: "reversal", previous: prev}) do
    "The vote had already settled as #{prev["status"] || "decided"}, with the outcome #{quoted(prev["outcome"])}: this was a reversal of a settled vote."
  end

  defp was(%{class: "preemption", standing: standing}) do
    "The vote was still open, with #{(standing || %{})["positions"] || "some"} position(s) already cast: the override ended it before the voters had finished."
  end

  defp was(_), do: ""

  defp quoted(nil), do: "(none recorded)"
  defp quoted(value), do: "\"" <> clip(value) <> "\""

  defp explain("undocketed", _act),
    do:
      "Every override of a vote should be followed by a review by the audit committee. No item in the committee's queue (the auditor docket) names this one, so that review never started."

  defp explain("unreviewed", _act),
    do:
      "Its review by the audit committee opened and is still pending two days or more after the override. Such a review normally finishes within the hour."

  defp explain("corrected", _act),
    do:
      "The audit committee reviewed it and ruled that it should not have been made. (The committee's name for that verdict is `corrected`: it names the ruling, not a repair.) A ruling does not change a pipeline, so the forced outcome is still what the record shows."

  defp explain("committee", _act),
    do:
      "The audit committee made this override itself, on a vote of its own seats, during the audit named as the authority above. " <>
        "The committee does not review its own acts, so nobody outside it has looked at this one yet. This item is that look."

  defp explain("unwarranted", act) do
    missing = act[:warrant_missing] || []

    what =
      [
        if("reason" in missing, do: "no reason was given"),
        if("seen" in missing, do: "the record of the vote being overridden was not read first")
      ]
      |> Enum.reject(&is_nil/1)

    "It was made without the warrant an override of a vote must carry" <>
      if(what == [], do: ".", else: ": " <> Enum.join(what, ", and ") <> ".")
  end

  defp explain(other, _act), do: to_string(other)

  defp step_two(findings) do
    cond do
      "committee" in findings ->
        "Read the committee's own report of that audit: `audit_reports` lists the reports, with the seats' positions and the reason they gave for the override."

      "corrected" in findings ->
        "Read the committee's report on it: `audit_reports` lists the reports, with what each one ruled and asked for."

      true ->
        "Check whether a committee has looked at it since: `audit_reports` lists the published reports."
    end
  end

  defp raise_item(act, opts) do
    attrs = board_attrs(act)
    pending = Keyword.get(opts, :board_pending, &Crane.AddressBoard.all_pending/0)
    create = Keyword.get(opts, :board_create, &Crane.AddressBoard.create/1)

    if Enum.any?(pending.(), &(Map.get(&1, "source_id") == attrs["source_id"])) do
      :duplicate
    else
      case create.(attrs) do
        {:ok, item} ->
          Logger.warning(
            "[override_review] #{act.pipeline}: #{Enum.join(act.findings, ", ")} -> #{item["id"]}"
          )

        other ->
          Logger.warning("[override_review] board create failed: #{inspect(other, limit: 5)}")
      end
    end
  rescue
    e -> Crane.FailSoft.record("override_review.raise_item", e)
  catch
    :exit, reason -> Crane.FailSoft.record("override_review.raise_item", {:exit, reason})
  end

  defp read(fetch, stream, limit) do
    case fetch.(stream, limit) do
      {:ok, events, _meta} -> {Enum.map(events, &string_payload/1), length(events) >= limit}
      _ -> {[], false}
    end
  end

  defp string_payload(%{payload: %{} = p} = row), do: %{row | payload: stringify(p)}
  defp string_payload(row), do: Map.put(row, :payload, %{})

  defp stringify(%{} = m) when not is_struct(m),
    do: Map.new(m, fn {k, v} -> {to_string(k), stringify(v)} end)

  defp stringify(l) when is_list(l), do: Enum.map(l, &stringify/1)
  defp stringify(v), do: v

  defp iso(%DateTime{} = t), do: t |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp iso(_), do: nil

  defp clip(nil), do: nil

  defp clip(value) do
    text = text(value)

    if String.length(text) > 300,
      do: String.slice(text, 0, 300) <> " [cut at 300 of #{String.length(text)} characters]",
      else: text
  end

  defp text(value) when is_binary(value), do: value
  defp text(value), do: inspect(value, limit: 30, printable_limit: 600)
end
