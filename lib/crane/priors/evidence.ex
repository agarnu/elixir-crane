# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Priors.Evidence do
  @moduledoc """
  Records and reviews evidence for untested priors. When an untested prior is shown to a job,
  the module appends an exposure row to a JSONL file, and it also records later restatements
  and contradictions. It tallies these rows per prior and decides when enough evidence has
  built up for the operator to validate the prior, or when a prior has stayed unused past a
  maximum age. Items for the operator are placed on the address board and the prior is marked
  as surfaced, so the same item is not duplicated. Held priors are rechecked during review,
  and those that contradict others or fit poorly are escalated.
  - record_exposures/4 records exposures for a job's untested priors when provenance counts
    them.
  - tally/2 summarizes exposures, successes, active days, and restatements for one prior.
  - due/3 decides whether a prior needs an evidence or dormant review.
  - review/1 rechecks held priors and surfaces due or escalated items.
  - surface/3 creates or deduplicates an operator item and marks the prior as surfaced.
  """

  require Logger

  alias Crane.{AddressBoard, EventLog, JsonSafe, Priors}

  @default_path "/data/reflexion/priors-evidence.jsonl"
  @default_min_uses 5
  @default_min_days 2
  @default_max_days 30

  def path do
    case Application.get_env(:crane, :priors_evidence_path) do
      p when is_binary(p) and p != "" -> p
      _ -> @default_path
    end
  end

  def thresholds do
    %{
      min_uses: Application.get_env(:crane, :priors_evidence_min_uses, @default_min_uses),
      min_days: Application.get_env(:crane, :priors_evidence_min_days, @default_min_days),
      max_days: Application.get_env(:crane, :priors_untested_max_days, @default_max_days)
    }
  end

  @spec record_exposures(String.t(), [String.t()], :success | :not_success | :halt, keyword()) ::
          :ok
  def record_exposures(job_id, prior_ids, outcome, opts \\ [])

  def record_exposures(_job_id, _ids, :halt, _opts), do: :ok
  def record_exposures(_job_id, [], _outcome, _opts), do: :ok

  def record_exposures(job_id, prior_ids, outcome, opts)
      when is_binary(job_id) and is_list(prior_ids) do
    scope = Keyword.get_lazy(opts, :scope, fn -> Crane.Context.Provenance.scope(job_id) end)

    if Crane.Context.Provenance.counts?(scope, :experience) do
      untested =
        prior_ids
        |> Enum.uniq()
        |> Enum.map(&Priors.get/1)
        |> Enum.filter(&(&1 && &1["verification"] == "untested"))

      for p <- untested,
          do:
            record(p["id"], "exposure", job_id, %{outcome: Atom.to_string(outcome), scope: scope})

      for p <- untested, do: maybe_surface(Priors.get(p["id"]))
    end

    :ok
  rescue
    e ->
      Logger.warning("[priors.evidence] #{job_id}: #{Exception.message(e)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  @spec record(String.t(), String.t(), String.t() | nil, map()) :: :ok | {:error, term()}
  def record(prior_id, kind, job_id, extra \\ %{}) when is_binary(prior_id) and is_binary(kind) do
    row =
      %{"prior_id" => prior_id, "kind" => kind, "job_id" => job_id, "at" => now()}
      |> Map.merge(Map.new(extra, fn {k, v} -> {to_string(k), v} end))

    file = path()

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(file, JsonSafe.encode!(row) <> "\n", [:append]) do
      safe_log("prior_evidence", row)
      :ok
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @spec rows() :: [map()]
  def rows, do: Crane.Jsonl.rows(path(), tag: "priors_evidence.rows")

  @spec tally(String.t(), [map()]) :: map()
  def tally(prior_id, rows \\ rows()) do
    mine = Enum.filter(rows, &(&1["prior_id"] == prior_id))
    exposures = Enum.filter(mine, &(&1["kind"] == "exposure"))

    %{
      exposures: length(exposures),
      successes: Enum.count(exposures, &(&1["outcome"] == "success")),
      days:
        exposures |> Enum.map(&String.slice(&1["at"] || "", 0, 10)) |> Enum.uniq() |> length(),
      jobs: exposures |> Enum.map(& &1["job_id"]) |> Enum.uniq() |> Enum.take(-5),
      restated: Enum.count(mine, &(&1["kind"] == "restated")),
      contradicted: Enum.count(mine, &(&1["kind"] == "contradicted"))
    }
  end

  @spec due(map(), map(), DateTime.t()) :: {:evidence | :dormant, map()} | nil
  def due(prior, tally, now \\ DateTime.utc_now())

  def due(%{"verification" => "untested"} = prior, tally, now) do
    th = thresholds()
    reasons = prior |> Map.get("surfaced", []) |> Enum.map(& &1["reason"])

    cond do
      tally.exposures >= th.min_uses and tally.days >= th.min_days and "evidence" not in reasons ->
        {:evidence, tally}

      age_days(prior, now) >= th.max_days and "dormant" not in reasons and
          "evidence" not in reasons ->
        {:dormant, tally}

      true ->
        nil
    end
  end

  def due(_prior, _tally, _now), do: nil

  defp age_days(prior, now) do
    case DateTime.from_iso8601(prior["at"] || "") do
      {:ok, at, _} -> DateTime.diff(now, at, :second) / 86_400
      _ -> 0
    end
  end

  defp maybe_surface(nil), do: :ok

  defp maybe_surface(prior) do
    case due(prior, tally(prior["id"])) do
      {reason, t} -> surface(prior, Atom.to_string(reason), %{tally: t})
      nil -> :ok
    end
  end

  @spec review(keyword()) :: map()
  def review(opts \\ []) do
    if Priors.enabled?() do
      now = Keyword.get(opts, :now, DateTime.utc_now())
      all = Priors.all()
      rows = rows()

      rechecked =
        for p <- all,
            p["verification"] == "held",
            p["hold_reason"] == "check_pending",
            do: {p["id"], Crane.Priors.Admission.recheck(p, opts)}

      surfaced =
        for p <- Priors.all(),
            p["verification"] == "untested",
            {reason, t} <- [due(p, tally(p["id"], rows), now)] do
          surface(p, Atom.to_string(reason), %{tally: t})
          {p["id"], reason}
        end
        |> Kernel.++(
          for p <- Priors.all(),
              p["verification"] == "held",
              p["hold_reason"] in ["contradicts", "ill_fitting"],
              (p["surfaced"] || []) == [] do
            surface(p, "escalation", %{findings: [], admission: p["admission"]})
            {p["id"], :escalation}
          end
        )

      result = %{
        rechecked: rechecked,
        surfaced: surfaced,
        untested: Enum.count(Priors.all(), &(&1["verification"] == "untested")),
        held: Enum.count(Priors.all(), &(&1["verification"] == "held"))
      }

      safe_log("priors_review", %{
        rechecked: length(rechecked),
        surfaced: length(surfaced),
        untested: result.untested,
        held: result.held
      })

      result
    else
      %{rechecked: [], surfaced: [], untested: 0, held: 0}
    end
  rescue
    e ->
      Logger.warning("[priors.evidence] review failed: #{Exception.message(e)}")
      %{rechecked: [], surfaced: [], untested: 0, held: 0, error: Exception.message(e)}
  end

  def source_id(prior_id, reason), do: "prior-#{reason}:#{prior_id}"

  @spec surface(map(), String.t(), map()) :: :ok
  def surface(prior, reason, details) when is_map(prior) and is_binary(reason) do
    attrs = item(prior, reason, details)
    board = Application.get_env(:crane, :priors_board_fn, &AddressBoard.create/1)

    pending? =
      try do
        Enum.any?(AddressBoard.all_pending(), &(&1["source_id"] == attrs["source_id"]))
      rescue
        _ -> false
      catch
        :exit, _ -> false
      end

    board_id =
      if pending? do
        nil
      else
        case board.(attrs) do
          {:ok, %{"id" => id}} -> id
          {:ok, _} -> "created"
          _ -> nil
        end
      end

    if pending? or board_id, do: Priors.mark_surfaced(prior["id"], reason, board_id)
    :ok
  rescue
    e ->
      Logger.warning("[priors.evidence] surface #{prior["id"]} failed: #{Exception.message(e)}")
      :ok
  catch
    :exit, _ -> :ok
  end

  @spec close_surfaced(map() | nil) :: :ok
  def close_surfaced(%{"surfaced" => marks}) when is_list(marks) do
    for %{"board_id" => id} <- marks, is_binary(id) and id != "created" do
      try do
        AddressBoard.archive(id)
      rescue
        _ -> :ok
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  def close_surfaced(_), do: :ok

  @doc false
  def item(prior, reason, details) do
    id = prior["id"]
    short = prior["text"] |> to_string() |> String.slice(0, 90)
    words = if is_binary(prior["quote"]), do: "The operator's words: \"#{prior["quote"]}\". ", else: ""
    anchors = Enum.map_join(prior["anchors"] || [], ", ", & &1["job_id"])

    {title, why, ask} =
      case reason do
        "escalation" ->
          {"Prior needs your clarification: #{short}", escalation_why(prior, details),
           "Held, not shown to any job. Say which is right: keep it (verification untested or verified), " <>
             "correct it (POST /priors with supersedes #{id}), or drop it (POST /priors/#{id}/retract)."}

        "evidence" ->
          {"Untested prior ready for your validation: #{short}", evidence_why(details[:tally]),
           "Still shown to jobs as untested. Validate it (POST /priors/#{id}/verification {\"verification\":\"verified\"}), " <>
             "correct it (POST /priors with supersedes #{id}), or retract it."}

        "dormant" ->
          {"Untested prior never became relevant: #{short}",
           "Recorded #{String.slice(prior["at"] || "", 0, 10)}; in #{thresholds().max_days} days it was shown to " <>
             "#{(details[:tally] || %{})[:exposures] || 0} job(s), short of the #{thresholds().min_uses} the evidence bar needs.",
           "Keep it untested, mark it verified, or retract it (POST /priors/#{id}/retract)."}
      end

    %{
      "title" => title,
      "role" => "user",
      "channel" => "crane",
      "status" => "pending",
      "priority" => if(reason == "escalation", do: "high", else: "normal"),
      "source_id" => source_id(id, reason),
      "context" =>
        "#{words}Crane recorded: \"#{prior["text"]}\" (about: #{prior["when"]}). #{why} " <>
          "Prior #{id}, learned on #{anchors}. Source: #{prior["source"]}.",
      "next_step" => ask,
      "tags" => ["crane", "priors", reason]
    }
  end

  defp escalation_why(prior, details) do
    findings = details[:findings] || []
    fid = details[:fidelity] || %{}

    contra =
      for {:contradicts, p, why} <- findings do
        "It seems to contradict #{p["id"]} (#{p["verification"]}): \"#{p["text"]}\"#{if why, do: " — #{why}", else: ""}."
      end

    fit =
      case {prior["hold_reason"], fid[:relation]} do
        {"ill_fitting", rel} when rel in [:broader, :different, :opposite] ->
          ["#{fit_phrase(rel)}#{if fid[:why], do: " — #{fid[:why]}", else: ""}."]

        {"ill_fitting", _} ->
          [
            "The record seemed not to say what your words say (#{inspect(get_in(prior, ["admission", "fidelity"]))})."
          ]

        _ ->
          []
      end

    Enum.join(contra ++ fit, " ")
  end

  defp fit_phrase(:broader), do: "The record applies your point more widely than your words do"
  defp fit_phrase(:different), do: "The record says something your words do not"
  defp fit_phrase(:opposite), do: "The record says the opposite of your words"

  defp evidence_why(nil), do: ""

  defp evidence_why(t) do
    "Shown to #{t.exposures} job(s) on #{t.days} day(s); #{t.successes} ended in a verified completion, " <>
      "#{t.exposures - t.successes} did not (a job's success is context for your decision, not proof the prior is right)" <>
      if(t.restated > 0, do: "; you restated it #{t.restated} time(s)", else: "") <>
      if(t.contradicted > 0,
        do: "; a later message of yours seemed to contradict it #{t.contradicted} time(s)",
        else: ""
      ) <>
      ". Recent jobs: #{Enum.join(t.jobs, ", ")}."
  end

  defp safe_log(type, payload) do
    EventLog.append("priors", type, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
