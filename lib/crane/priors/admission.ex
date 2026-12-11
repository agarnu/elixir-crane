# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Priors.Admission do
  @moduledoc """
  Admits knowledge that operators teach in chat messages into the priors store. For each
  message it reads candidate teaching units, requires every quote to be a verbatim span of
  that message, and compares each unit against stored priors. Each unit is recorded, restated
  against an existing prior, held for escalation or a later recheck, or dropped as a request
  about the work rather than knowledge. Intake is gated by the priors feature flag and a
  channel allowlist, runs asynchronously by default, and writes its outcomes to the job's
  event log.
  - after_reply/5 runs intake for a sent reply when intake is enabled and the channel is
    allowed.
  - from_message/3 returns one result map per teaching unit read from a message.
  - assess/2 classifies a candidate as record, restated, escalate, pending, or dropped.
  - recheck/2 re-runs assessment for a prior held with the check_pending reason.
  - Configuration keys: :priors_intake, :priors_intake_channels, and :priors_intake_async.
  """

  require Logger

  alias Crane.{EventLog, Priors}
  alias Crane.Discovery.Lexical
  alias Crane.Jobs.TeachingReading
  alias Crane.Priors.{Evidence, RelationReading}

  @by "crane:teaching-intake"
  @default_channels ["telegram_operator", "operator"]
  @neighbour_jaccard 0.2
  @max_neighbours 4
  @antecedent_min_shared 6
  @antecedent_margin 1.5

  @ill_fitting [:broader, :different, :opposite]
  @same String.to_atom("same")
  @faithful [@same, :narrower]

  def enabled?,
    do: Priors.enabled?() and Application.get_env(:crane, :priors_intake, true) != false

  def channels, do: Application.get_env(:crane, :priors_intake_channels, @default_channels)

  @spec after_reply(
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          term()
        ) :: :ok
  def after_reply(text, job_id, channel, at, conversation_id \\ nil) do
    if is_binary(text) and is_binary(job_id) and enabled?() and channel in channels() do
      run = fn ->
        from_message(text, job_id, channel: channel, at: at, conversation_id: conversation_id)
      end

      if Application.get_env(:crane, :priors_intake_async, true),
        do: Crane.Background.start(:priors_intake, run),
        else: run.()
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec from_message(String.t() | nil, String.t() | nil, keyword()) :: [map()]
  def from_message(message, job_id, opts \\ [])

  def from_message(message, job_id, opts) when is_binary(message) and is_binary(job_id) do
    channel = opts[:channel]

    if enabled?() and channel in channels() and String.trim(message) != "" do
      reading =
        TeachingReading.units(message, Keyword.take(opts, [:complete_fn]) ++ [job_id: job_id])

      about = if reading.units != [], do: antecedent(message, job_id, opts)
      opts = Keyword.put(opts, :antecedent, about)

      results =
        Enum.map(reading.units, fn unit ->
          case TeachingReading.verbatim_span(unit.quote, message) do
            {:ok, words} ->
              %{unit | quote: words}
              |> reason_in(message)
              |> candidate(message, job_id, opts)
              |> propose(Keyword.put(opts, :job_id, job_id))

            :error ->
              %{decision: :dropped, reason: "quote not in the message", quote: unit.quote}
          end
        end)

      if reading.units != [] or reading.source != :llm do
        append(job_id, "teaching_units", %{
          source: reading.source,
          model: reading.model,
          units: length(reading.units),
          at_cap: Map.get(reading, :at_cap, false) == true,
          message_clipped: String.length(message) > 4_000,
          results:
            Enum.map(
              results,
              &Map.take(&1, [:decision, :prior_id, :reason, :hold_reason, :anchored])
            ),
          antecedent: about && Map.drop(about, [:texts])
        })
      end

      results
    else
      []
    end
  rescue
    e ->
      Logger.warning("[priors.admission] #{job_id}: #{Exception.message(e)}")
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("priors_admission.from_message", {:exit, reason})
      []
  end

  def from_message(_, _, _), do: []

  @doc false
  def candidate(unit, message, job_id, opts) do
    date = (opts[:at] || DateTime.utc_now() |> DateTime.to_iso8601()) |> String.slice(0, 10)
    about = opts[:antecedent] || %{jobs: [], texts: %{}}

    %{
      "text" => unit.text,
      "when" => unit.about || unit.text,
      "quote" => unit.quote,
      "kind" => unit.kind,
      "anchors" => Enum.uniq([job_id | about.jobs]),
      "anchor_text" => Crane.Channels.Intake.original_message(message),
      "anchor_texts" => about.texts,
      "channel" => opts[:channel],
      "message_sha" =>
        :crypto.hash(:sha256, message) |> Base.encode16(case: :lower) |> binary_part(0, 16),
      "source" =>
        "operator, #{opts[:channel] || "chat"} message, #{date} (#{job_id}); recorded by crane from the operator's words",
      "basis" => Map.get(unit, :basis, "observed"),
      "reason" => Map.get(unit, :reason)
    }
  end

  @hedge ~r/\b(may(?:be)?|might|perhaps|possibly|probably|seems?|seemingly|apparently|i think|i guess|i feel|i suspect)\b/iu

  @doc false
  def reason_in(%{basis: "reasoned", reason: r} = unit, message) when is_binary(r) do
    with {:ok, words} <- TeachingReading.verbatim_span(r, message),
         false <- Regex.match?(@hedge, words) or Regex.match?(@hedge, unit.quote) do
      %{unit | reason: words}
    else
      _ -> %{unit | basis: "observed", reason: nil}
    end
  end

  def reason_in(unit, _), do: Map.merge(unit, %{basis: "observed", reason: nil})

  @spec propose(map(), keyword()) :: map()
  def propose(cand, opts \\ []) do
    verdict = assess(cand, opts)
    write(cand, verdict, opts)
  end

  defp write(cand, %{decision: :restated, restates: existing} = v, opts) do
    Evidence.record(existing["id"], "restated", opts[:job_id], %{quote: cand["quote"]})

    anchored =
      case Priors.add_anchors(existing["id"], cand["anchors"] || [],
             by: @by,
             anchor_fn: anchor_fn(cand),
             note: "restated by Operator (#{opts[:job_id]})"
           ) do
        {:ok, _, added} -> added
        _ -> []
      end

    promoted =
      if existing["verification"] == "untested" and v.fidelity.relation == @same do
        case Priors.set_verification(
               existing["id"],
               "verified",
               "restated by Operator (#{opts[:job_id]}): \"#{cand["quote"]}\"",
               by: @by
             ) do
          {:ok, _} ->
            Evidence.close_surfaced(existing)
            true

          _ ->
            false
        end
      else
        false
      end

    %{decision: :restated, prior_id: existing["id"], promoted: promoted, anchored: anchored}
  end

  defp write(cand, %{decision: :dropped} = v, _opts) do
    %{
      decision: :dropped,
      reason: "a request about the work at hand, not knowledge: #{v.fidelity.why}",
      quote: cand["quote"]
    }
  end

  defp write(cand, %{decision: decision} = v, opts) do
    {verification, hold} =
      case decision do
        :record -> {standing(cand, v), nil}
        :escalate -> {"held", v.hold_reason}
        :pending -> {"held", "check_pending"}
      end

    fields = %{
      "kind" => cand["kind"],
      "hold_reason" => hold,
      "admission" => summary(v),
      "channel" => cand["channel"],
      "message_sha" => cand["message_sha"],
      "basis" => cand["basis"],
      "reason" => cand["reason"]
    }

    case Priors.add(Map.take(cand, ~w(text when source quote anchors supersedes)),
           by: @by,
           verification: verification,
           anchor_fn: anchor_fn(cand),
           fields: fields
         ) do
      {:ok, prior} ->
        for {:contradicts, other, _note} <- v.findings,
            other["verification"] == "untested",
            do:
              Evidence.record(other["id"], "contradicted", opts[:job_id], %{by_prior: prior["id"]})

        if decision == :escalate,
          do: Evidence.surface(prior, "escalation", %{findings: v.findings, fidelity: v.fidelity})

        %{decision: decision, prior_id: prior["id"], hold_reason: hold}

      {:duplicate, prior} ->
        %{decision: :duplicate, prior_id: prior["id"]}

      {:error, reason} ->
        %{decision: :error, reason: inspect(reason)}
    end
  end

  @spec standing(map(), map()) :: String.t()
  def standing(cand, v) do
    if cand["basis"] == "reasoned" and is_binary(cand["reason"]) and cand["reason"] != "" and
         v.fidelity.relation == @same and
         v.findings |> Enum.all?(&(not match?({:contradicts, _, _}, &1))),
       do: "verified",
       else: "untested"
  end

  defp anchor_fn(cand) do
    [own | _] = cand["anchors"] ++ [nil]
    texts = cand["anchor_texts"] || %{}
    anchor_text = cand["anchor_text"]

    fn
      ^own when is_binary(anchor_text) and anchor_text != "" -> {:ok, anchor_text}
      id -> with :error <- Map.fetch(texts, id), do: Priors.anchor_text_for(id)
    end
  end

  @spec antecedent(String.t(), String.t() | nil, keyword()) :: map()
  def antecedent(message, job_id, opts \\ []) do
    none = %{jobs: [], texts: %{}, from: nil, shared: 0, runner_up: 0, unresolved: []}
    conv = opts[:conversation_id]

    if is_nil(conv) or not is_binary(opts[:channel]) do
      Map.put(none, :why, "no conversation")
    else
      turns_fn = Keyword.get(opts, :turns_fn, &Crane.Channels.ConversationHistory.turns/2)
      before = before_fn(opts[:at])
      turns = opts[:channel] |> turns_fn.(conv) |> Enum.filter(&before.(&1["at"]))

      last_own =
        turns
        |> Enum.with_index()
        |> Enum.filter(fn {t, _} -> t["role"] == "user" end)
        |> List.last()

      window = if last_own, do: Enum.drop(turns, elem(last_own, 1) + 1), else: turns

      m = message |> Lexical.tokens() |> MapSet.new()

      ranked =
        window
        |> Enum.flat_map(fn t ->
          ref = if is_map(t["ref"]), do: t["ref"], else: %{}

          case t["job_id"] || ref["job_id"] do
            id when is_binary(id) and id != job_id ->
              [{id, t["text"] || "", t["at"]}]

            _ ->
              []
          end
        end)
        |> Enum.group_by(&elem(&1, 0))
        |> Enum.map(fn {id, ts} ->
          stems =
            ts |> Enum.map(&elem(&1, 1)) |> Enum.join("\n") |> Lexical.tokens() |> MapSet.new()

          %{
            id: id,
            shared: MapSet.size(MapSet.intersection(m, stems)),
            at: ts |> Enum.map(&to_string(elem(&1, 2))) |> Enum.max()
          }
        end)
        |> Enum.sort(&({&1.shared, &1.at} >= {&2.shared, &2.at}))

      case ranked do
        [] ->
          Map.put(none, :why, "no job-bearing turn since the sender's previous message")

        [best | rest] ->
          runner =
            case rest do
              [r | _] -> r.shared
              [] -> 0
            end

          base = %{
            none
            | from: best.id,
              shared: best.shared,
              runner_up: runner
          }

          cond do
            best.shared < @antecedent_min_shared ->
              Map.put(
                base,
                :why,
                "best candidate shares #{best.shared} stems (< #{@antecedent_min_shared})"
              )

            best.shared < @antecedent_margin * runner ->
              Map.put(base, :why, "ambiguous: #{best.shared} vs #{runner} shared stems")

            true ->
              ids = [best.id]

              text_fn = Keyword.get(opts, :anchor_text_fn, &Priors.anchor_text_for/1)

              {ok, bad} =
                ids
                |> Enum.map(&{&1, text_fn.(&1)})
                |> Enum.split_with(&match?({_, {:ok, _}}, &1))

              %{
                base
                | jobs: Enum.map(ok, &elem(&1, 0)),
                  texts: Map.new(ok, fn {id, {:ok, t}} -> {id, t} end),
                  unresolved: Enum.map(bad, &elem(&1, 0))
              }
              |> Map.put(:why, if(ok == [], do: "no request text for #{Enum.join(ids, ", ")}"))
          end
      end
    end
  rescue
    e ->
      Logger.warning("[priors.admission] antecedent: #{Exception.message(e)}")

      %{
        jobs: [],
        texts: %{},
        from: nil,
        shared: 0,
        runner_up: 0,
        unresolved: [],
        why: "crashed"
      }
  end

  defp before_fn(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, cut, _} ->
        fn t ->
          case is_binary(t) && DateTime.from_iso8601(t) do
            {:ok, d, _} -> DateTime.compare(d, cut) == :lt
            _ -> false
          end
        end

      _ ->
        fn _ -> true end
    end
  end

  defp before_fn(_), do: fn _ -> true end

  @doc false
  def summary(v) do
    %{
      "decision" => Atom.to_string(v.decision),
      "fidelity" => %{"relation" => Atom.to_string(v.fidelity.relation), "why" => v.fidelity.why},
      "neighbours" =>
        Enum.map(v.findings, fn {rel, p, why} ->
          %{"id" => p["id"], "relation" => Atom.to_string(rel), "why" => why}
        end),
      "checked_at" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }
  end

  @spec assess(map(), keyword()) :: map()
  def assess(cand, opts \\ []) do
    rel =
      Keyword.get(
        opts,
        :relation_fn,
        &RelationReading.relation(&1, Keyword.take(opts, [:job_id]))
      )

    store =
      Keyword.get_lazy(opts, :priors, &Priors.offerable/0)
      |> Enum.reject(
        &(&1["id"] == cand["id"] or
            (is_binary(cand["message_sha"]) and &1["message_sha"] == cand["message_sha"]))
      )

    fidelity =
      case cand["quote"] do
        q when is_binary(q) and q != "" ->
          rel.({:fidelity, q, cand["text"], cand["anchor_text"] || q})

        _ ->
          %{relation: @same, why: "no quote to compare (written by Engineer)", source: :none}
      end

    findings = neighbour_findings(cand, store, Keyword.put(opts, :relation_fn, rel))

    contradicts = for {:contradicts, _, _} = f <- findings, do: f
    agrees = for {:agrees, p, _} <- findings, do: p
    unknown? = fidelity.relation == :unknown or Enum.any?(findings, &match?({:unknown, _, _}, &1))

    {decision, hold} =
      cond do
        fidelity.relation == :one_off -> {:dropped, nil}
        contradicts != [] -> {:escalate, "contradicts"}
        fidelity.relation in @ill_fitting -> {:escalate, "ill_fitting"}
        unknown? -> {:pending, "check_pending"}
        agrees != [] and fidelity.relation in @faithful -> {:restated, nil}
        true -> {:record, nil}
      end

    %{
      decision: decision,
      hold_reason: hold,
      fidelity: fidelity,
      findings: findings,
      restates: if(decision == :restated, do: hd(agrees))
    }
  rescue
    e ->
      Logger.warning("[priors.admission] assess crashed: #{Exception.message(e)}")

      %{
        decision: :pending,
        hold_reason: "check_pending",
        fidelity: %{relation: :unknown, why: nil},
        findings: [],
        restates: nil
      }
  end

  @spec neighbour_findings(map(), [map()], keyword()) :: [{atom(), map(), String.t() | nil}]
  def neighbour_findings(cand, store, opts \\ []) do
    rel =
      Keyword.get(
        opts,
        :relation_fn,
        &RelationReading.relation(&1, Keyword.take(opts, [:job_id]))
      )

    cand
    |> neighbours(store, opts)
    |> Enum.map(fn p -> {p, rel.({:neighbour, statement(p), statement(cand)})} end)
    |> Enum.map(fn {p, r} -> {r.relation, p, r.why} end)
  end

  defp statement(p), do: "About: #{p["when"]}\n#{p["text"]}"

  @spec neighbours(map(), [map()], keyword()) :: [map()]
  def neighbours(_cand, [], _opts), do: []

  def neighbours(cand, store, opts) do
    ropts = [priors: store, limit: @max_neighbours] ++ Keyword.take(opts, [:embed_query])
    by_id = Map.new(store, &{&1["id"], &1})

    via_relevant =
      [cand["anchor_text"], statement(cand)]
      |> Enum.filter(&(is_binary(&1) and String.trim(&1) != ""))
      |> Enum.flat_map(fn q ->
        q |> Priors.relevant(ropts) |> elem(0) |> Enum.map(&{&1.prior["id"], &1.score})
      end)

    stems = cand |> statement() |> Lexical.tokens() |> MapSet.new()

    via_overlap =
      store
      |> Enum.map(&{&1["id"], Priors.jaccard(stems, statement(&1))})
      |> Enum.filter(fn {_, j} -> j >= @neighbour_jaccard end)

    (via_relevant ++ via_overlap)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Enum.map(fn {id, scores} -> {id, Enum.max(scores)} end)
    |> Enum.sort_by(fn {_, s} -> -s end)
    |> Enum.take(@max_neighbours)
    |> Enum.map(fn {id, _} -> Map.fetch!(by_id, id) end)
  end

  @spec recheck(map(), keyword()) :: atom()
  def recheck(%{"hold_reason" => "check_pending"} = prior, opts \\ []) do
    anchor = List.first(prior["anchors"] || []) || %{}
    v = assess(Map.put(prior, "anchor_text", anchor["text"]), opts)

    case v.decision do
      :dropped ->
        Priors.retract(
          prior["id"],
          "checks completed: a request about the work at hand, not knowledge",
          by: @by
        )

        :dropped

      d when d in [:record, :restated] ->
        Priors.set_verification(
          prior["id"],
          standing(prior, v),
          "checks completed: #{v.fidelity.relation}",
          by: @by
        )

        :record

      :escalate ->
        Priors.set_verification(prior["id"], "held", "checks completed",
          by: @by,
          hold_reason: v.hold_reason
        )

        Evidence.surface(Priors.get(prior["id"]) || prior, "escalation", %{
          findings: v.findings,
          fidelity: v.fidelity
        })

        :escalate

      :pending ->
        :pending
    end
  end

  defp append(job_id, type, payload) do
    EventLog.append("job:#{job_id}", type, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
