# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.TrajectoryExtractor do
  @moduledoc """
  Extracts reusable principles from a finished job's recorded turns and manages the resulting
  principle store. It decides whether a job produced a tool-sequence lesson, declines to mint
  a principle when the job ended on an infrastructure halt, and appends accepted principles to
  the store. It also handles retraction, supersession, and reinstatement with an append-only
  retraction stream, usage and outcome credit, pruning, retrieval and scoring, and export of
  labelled training data and abstract states.
  - extract: builds and records a principle from a job's context buffer
  - retrieve and retrieve_with_sources: returns top-scored principles for reuse
  - retract and supersede: withdraw principles with a recorded reason and actor
  - record_outcome and record_use: credit principles with success or use
  - export_training_data: writes labelled training records
  """

  require Logger
  @blocked_quote_lead "reporting it could not complete: '"
  @partial_quote_lead "the actor reported: '"

  @spec quotes_report?(term()) :: boolean()
  def quotes_report?(text) when is_binary(text),
    do: String.contains?(text, @blocked_quote_lead) or String.contains?(text, @partial_quote_lead)

  def quotes_report?(_), do: false

  alias Crane.{ContextBuffer, ContextHistory}
  alias Crane.Jobs.DoneStatus

  @default_path "/data/reflexion/principles.jsonl"
  @training_path "/data/reflexion/training-decoupled.jsonl"
  @abstract_state_path "/data/reflexion/abstract-states.jsonl"
  @warmup_threshold 15

  @spec extract(String.t()) :: {:ok, map()} | {:error, term()}
  def extract(job_id) do
    turns = ContextBuffer.get(job_id)

    if turns == [] do
      {:error, :no_context}
    else
      cause = verification_cause(job_id)
      record_injected_outcomes(job_id, turns, cause)

      case infrastructure_halt(turns) do
        nil -> extract_principle(job_id, turns, cause)
        halt -> decline_infrastructure_halt(job_id, turns, halt)
      end
    end
  end

  defp extract_principle(job_id, turns, cause) do
    principle = build_principle(job_id, turns, cause)

    if no_tool_lesson?(principle) do
      Logger.debug(
        "[trajectory] #{job_id} no tool-sequence lesson (tools: none, outcome: #{principle.outcome}) — not extracted"
      )

      {:error, :no_tool_lesson}
    else
      case append_principle(principle) do
        :ok ->
          Logger.info(
            "[trajectory] #{job_id} principle extracted: #{String.slice(principle.principle, 0..80)}"
          )

          record_sources(principle, job_id, turns)
          Crane.MemoryContradiction.after_principle(principle, lineage: lineage_of(job_id))
          {:ok, principle}

        {:error, reason} ->
          Logger.warning("[trajectory] #{job_id} failed to write principle: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp record_sources(principle, job_id, turns) do
    request =
      case ContextBuffer.get_job_meta(job_id) do
        %{goal: goal} when is_binary(goal) ->
          Crane.Reflexion.PrincipleSources.request_from_goal(goal)

        _ ->
          nil
      end || thought_goal(turns)

    report = turns |> Enum.filter(&(&1.role == "observation")) |> done_result_text()

    case Crane.Reflexion.PrincipleSources.put(principle.principle_id, job_id, request, report) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[trajectory] #{job_id} principle sources not recorded: #{inspect(reason)}"
        )
    end
  rescue
    e ->
      Logger.warning(
        "[trajectory] #{job_id} principle sources not recorded: #{Exception.message(e)}"
      )
  catch
    :exit, _ -> :ok
  end

  defp thought_goal(turns) do
    case extract_goal(turns) do
      "unknown" -> nil
      goal -> goal
    end
  end

  @doc false
  def lineage_of(job_id) do
    case Crane.ContextBuffer.get_job_meta(job_id) do
      %{parent_job: p} when is_binary(p) and p != "" -> :subjob
      _ -> :root
    end
  rescue
    _ -> :root
  catch
    :exit, _ -> :root
  end

  defp decline_infrastructure_halt(job_id, turns, halt) do
    evidence = halt_evidence(turns, halt)

    Crane.EventLog.append(
      "job:#{job_id}",
      "infrastructure_halt",
      Map.put(evidence, :reflexion, "not_minted")
    )

    Logger.info(
      "[trajectory] #{job_id} ended on an infrastructure halt (#{halt}) — no principle minted"
    )

    {:error, {:infrastructure_halt, halt}}
  end

  @spec halt_evidence([map()], atom()) :: map()
  def halt_evidence(turns, halt) do
    observations = Enum.filter(turns, &(turn_field(&1, :role) == "observation"))

    obs =
      if halt == :process_spawn_failed,
        do: Enum.find(observations, &spawn_failed_observation?/1),
        else: List.last(observations)

    error =
      case obs && turn_field(obs, :content) do
        %{} = m -> Map.get(m, :error) || Map.get(m, "error")
        _ -> nil
      end

    %{
      halt: to_string(halt),
      cause:
        error &&
          error |> then(&if(is_binary(&1), do: &1, else: inspect(&1))) |> String.slice(0, 300),
      tool: obs && turn_meta(obs, :tool_name),
      failure_class: obs && turn_meta(obs, :failure_class) |> then(&(&1 && to_string(&1))),
      step: obs && turn_meta(obs, :step),
      at: obs && turn_field(obs, :at)
    }
  end

  @spec warmup_threshold() :: pos_integer()
  def warmup_threshold, do: @warmup_threshold

  @retraction_stream "reflexion:retraction"

  @spec retract(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, 1} | {:error, :not_found} | {:error, {:bar_not_met, String.t()}}
  def retract(principle_id, reason, by \\ "operator", opts \\ []) when is_binary(principle_id) do
    case retract_where(
           &(Map.get(&1, "principle_id") == principle_id),
           reason,
           by,
           Keyword.delete(opts, :superseded_by)
         ) do
      {:ok, 0} -> {:error, :not_found}
      other -> other
    end
  end

  @spec supersede(String.t(), String.t() | nil, String.t(), String.t()) ::
          {:ok, 1} | {:error, :not_found}
  def supersede(principle_id, superseded_by, reason, by \\ "operator")
      when is_binary(principle_id) do
    case retract_where(&(Map.get(&1, "principle_id") == principle_id), reason, by,
           superseded_by: superseded_by
         ) do
      {:ok, 0} -> {:error, :not_found}
      ok -> ok
    end
  end

  @spec retract_where((map() -> boolean()), String.t(), String.t(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, {:bar_not_met, String.t()}}
  def retract_where(pred, reason, by \\ "operator", opts \\ []) when is_function(pred, 1) do
    all = read_all()
    {gone, kept} = Enum.split_with(all, pred)

    with false <- gone == [],
         {:ok, basis} <- retraction_basis(gone, by, opts) do
      stamped = stamp_retracted(gone, reason, by, Keyword.put(opts, :basis_stamp, basis))
      append_lines(retracted_path(), stamped)
      write_all(kept)
      Enum.each(stamped, &log_retraction/1)
      if basis, do: Enum.each(stamped, &clear_tags_of(&1, by))
      Logger.info("[trajectory] #{retracted_kind(opts)} #{length(gone)} principle(s): #{reason}")
      {:ok, length(gone)}
    else
      true ->
        {:ok, 0}

      {:error, {:bar_not_met, why}} = refused ->
        log_refusal(gone, reason, by, opts, why)
        Logger.warning("[trajectory] retraction of #{length(gone)} principle(s) refused: #{why}")
        refused
    end
  end

  defp retraction_basis(rows, by, opts) do
    if Keyword.has_key?(opts, :superseded_by) do
      {:ok, nil}
    else
      Enum.reduce_while(rows, {:ok, nil}, fn row, _ ->
        case Crane.Reflexion.LessonTags.retraction_bar(row, Keyword.put(opts, :by, by)) do
          {:ok, stamp} -> {:cont, {:ok, stamp}}
          refused -> {:halt, refused}
        end
      end)
    end
  end

  defp clear_tags_of(row, by) do
    Crane.Reflexion.LessonTags.clear_all(
      row["principle_id"] || "",
      "the lesson was retracted (#{row["retracted_basis"]})",
      by
    )
  rescue
    e ->
      Crane.FailSoft.record("trajectory_extractor.clear_tags_of", e)
      0
  end

  defp log_refusal(rows, reason, by, opts, why) do
    Crane.EventLog.append(@retraction_stream, "principle_retraction_refused", %{
      "principle_ids" => rows |> Enum.map(& &1["principle_id"]) |> Enum.take(20),
      "count" => length(rows),
      "reason" => reason,
      "by" => by,
      "basis" => opts |> Keyword.get(:basis) |> then(&(&1 && to_string(&1))),
      "why" => why
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp stamp_retracted(rows, reason, by, opts) do
    at = DateTime.utc_now() |> DateTime.to_iso8601()
    kind = retracted_kind(opts)

    Enum.map(rows, fn p ->
      p
      |> Map.put("retracted_at", at)
      |> Map.put("retracted_reason", reason)
      |> Map.put("retracted_by", by)
      |> Map.put("retracted_kind", kind)
      |> then(fn row ->
        case Keyword.get(opts, :superseded_by) do
          id when is_binary(id) -> Map.put(row, "superseded_by", id)
          _ -> row
        end
      end)
      |> then(fn row ->
        case Keyword.get(opts, :basis_stamp) do
          %{"basis" => basis} = stamp when is_binary(basis) ->
            row
            |> Map.put("retracted_basis", basis)
            |> Map.put("retracted_evidence", stamp["evidence"] || [])
            |> then(
              &if(stamp["verdicts"],
                do: Map.put(&1, "retracted_verdicts", stamp["verdicts"]),
                else: &1
              )
            )

          _ ->
            row
        end
      end)
    end)
  end

  defp retracted_kind(opts),
    do: if(Keyword.has_key?(opts, :superseded_by), do: "superseded", else: "retracted")

  defp log_retraction(row) do
    type =
      if row["retracted_kind"] == "superseded",
        do: "principle_superseded",
        else: "principle_retracted"

    Crane.EventLog.append(@retraction_stream, type, %{
      "principle_id" => row["principle_id"],
      "source_job" => row["source_job"],
      "actor_id" => row["actor_id"],
      "outcome" => row["outcome"],
      "use_count" => row["use_count"] || 0,
      "reason" => row["retracted_reason"],
      "by" => row["retracted_by"],
      "superseded_by" => row["superseded_by"],
      "basis" => row["retracted_basis"],
      "evidence" => row["retracted_evidence"],
      "principle" => String.slice(row["principle"] || "", 0, 200)
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec reinstate(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()}
          | {:error, :not_found | :already_live | :superseded | {:invalid, String.t()}}
  def reinstate(principle_id, reason, by \\ "operator", opts \\ [])
      when is_binary(principle_id) and is_binary(reason) do
    retracted = read_jsonl(retracted_path())
    live = read_all()

    idx =
      retracted
      |> Enum.with_index()
      |> Enum.filter(fn {r, _} ->
        r["principle_id"] == principle_id and is_nil(r["reinstated_at"])
      end)
      |> List.last()

    cond do
      Enum.any?(live, &(&1["principle_id"] == principle_id)) ->
        {:error, :already_live}

      idx == nil ->
        {:error, :not_found}

      elem(idx, 0)["retracted_kind"] == "superseded" ->
        {:error, :superseded}

      true ->
        {row, i} = idx
        at = DateTime.utc_now() |> DateTime.to_iso8601()
        tag = Keyword.get(opts, :tag)

        case tag && check_tag(tag, by) do
          {:error, _} = invalid ->
            invalid

          _ ->
            past =
              row
              |> Map.take(
                ~w(retracted_at retracted_by retracted_reason retracted_kind retracted_basis retracted_evidence)
              )
              |> Map.merge(%{
                "reinstated_at" => at,
                "reinstated_by" => by,
                "reinstated_reason" => reason
              })

            restored =
              row
              |> Map.drop(
                ~w(retracted_at retracted_by retracted_reason retracted_kind retracted_basis retracted_evidence retracted_verdicts superseded_by)
              )
              |> Map.put("retraction_history", (row["retraction_history"] || []) ++ [past])

            marked =
              Map.merge(row, %{
                "reinstated_at" => at,
                "reinstated_by" => by,
                "reinstated_reason" => reason
              })

            write_all(live ++ [restored])
            write_lines(retracted_path(), List.replace_at(retracted, i, marked))

            log_reinstatement(restored, past)
            Logger.info("[trajectory] reinstated #{principle_id} by #{by}: #{reason}")

            if tag do
              t = tag_attrs(tag, by)
              Crane.Reflexion.LessonTags.tag(principle_id, t["tag"], t)
            end

            {:ok, restored}
        end
    end
  end

  defp check_tag(tag, by) do
    t = tag_attrs(tag, by)

    case Crane.Reflexion.LessonTags.validate(t["tag"], t) do
      {:ok, _} -> :ok
      invalid -> invalid
    end
  end

  defp tag_attrs(tag, by),
    do: tag |> Map.new(fn {k, v} -> {to_string(k), v} end) |> Map.put_new("by", by)

  defp write_lines(path, rows) do
    tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"
    File.write!(tmp_path, Enum.map_join(rows, "", &(Jason.encode!(&1) <> "\n")))
    File.rename!(tmp_path, path)
  end

  defp log_reinstatement(row, past) do
    Crane.EventLog.append(@retraction_stream, "principle_reinstated", %{
      "principle_id" => row["principle_id"],
      "source_job" => row["source_job"],
      "actor_id" => row["actor_id"],
      "outcome" => row["outcome"],
      "retracted_at" => past["retracted_at"],
      "retracted_by" => past["retracted_by"],
      "retracted_reason" => past["retracted_reason"],
      "reason" => past["reinstated_reason"],
      "by" => past["reinstated_by"],
      "principle" => String.slice(row["principle"] || "", 0, 200)
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec backfill_principle_ids() :: {:ok, non_neg_integer()}
  def backfill_principle_ids do
    all = read_all()
    missing = Enum.count(all, &(Map.get(&1, "principle_id") in [nil, ""]))
    if missing > 0, do: write_all(Enum.map(all, &ensure_principle_id/1))
    {:ok, missing}
  end

  @merge_reason_tail " (merged: counters summed onto it)"

  @spec merge_exact_duplicates(String.t()) ::
          {:ok, %{groups: non_neg_integer(), superseded: non_neg_integer()}}
  def merge_exact_duplicates(by \\ "memory_reconciler") do
    all = read_all() |> Enum.map(&ensure_principle_id/1)

    groups =
      all
      |> Enum.group_by(&Map.get(&1, "principle"))
      |> Map.values()
      |> Enum.filter(&(length(&1) > 1))

    if groups == [] do
      {:ok, %{groups: 0, superseded: 0}}
    else
      plans = Enum.map(groups, &plan_merge/1)

      gone_ids =
        plans
        |> Enum.flat_map(fn {_s, others} -> Enum.map(others, & &1["principle_id"]) end)
        |> MapSet.new()

      survivors = Map.new(plans, fn {s, _} -> {s["principle_id"], s} end)

      kept =
        all
        |> Enum.reject(&MapSet.member?(gone_ids, &1["principle_id"]))
        |> Enum.map(&Map.get(survivors, &1["principle_id"], &1))

      stamped =
        Enum.flat_map(plans, fn {s, others} ->
          stamp_retracted(
            others,
            "exact duplicate of #{s["principle_id"]}" <> @merge_reason_tail,
            by,
            superseded_by: s["principle_id"]
          )
        end)

      append_lines(retracted_path(), stamped)
      write_all(kept)
      Enum.each(stamped, &log_retraction/1)

      Enum.each(stamped, fn row ->
        try do
          Crane.Reflexion.LessonTags.carry(row["principle_id"] || "", row["superseded_by"] || "")
        rescue
          e ->
            Crane.FailSoft.record("trajectory_extractor.carry_tags", e)
            0
        end
      end)

      Logger.info(
        "[trajectory] merged #{length(groups)} duplicate group(s), superseded #{length(stamped)} row(s)"
      )

      {:ok, %{groups: length(groups), superseded: length(stamped)}}
    end
  end

  defp plan_merge(rows) do
    survivor =
      rows
      |> Enum.with_index()
      |> Enum.max_by(fn {r, idx} -> {Map.get(r, "use_count") || 0, idx} end)
      |> elem(0)

    others = Enum.reject(rows, &(&1["principle_id"] == survivor["principle_id"]))
    sum = fn key -> Enum.sum(Enum.map(rows, &(Map.get(&1, key) || 0))) end
    uses = sum.("use_count")
    successes = sum.("success_count")

    merged =
      survivor
      |> Map.put("use_count", uses)
      |> Map.put("success_count", successes)
      |> Map.put("a3_use_count", sum.("a3_use_count"))
      |> Map.put("a3_success_count", sum.("a3_success_count"))
      |> Map.put("score", (successes + 1) / (uses + 2))
      |> Map.put(
        "merged_source_jobs",
        Enum.uniq((survivor["merged_source_jobs"] || []) ++ Enum.map(others, & &1["source_job"]))
      )

    {merged, others}
  end

  @goal_lead ~r/^For tasks like '(.*?)', /
  @overcome_outcomes ~w(blocked partial unverified salvaged halted failure)

  @spec supersede_overcome_blocks(String.t()) ::
          {:ok, %{groups: non_neg_integer(), superseded: non_neg_integer()}}
  def supersede_overcome_blocks(by \\ "memory_reconciler") do
    all = read_all() |> Enum.map(&ensure_principle_id/1)

    plans =
      all
      |> Enum.filter(&(goal_snippet(&1) not in [nil, ""]))
      |> Enum.group_by(fn r -> {goal_snippet(r), r["actor_id"]} end)
      |> Map.values()
      |> Enum.flat_map(fn rows ->
        sorted = Enum.sort_by(rows, & &1["extracted_at"])

        case sorted |> Enum.filter(&(&1["outcome"] == "success")) |> List.last() do
          nil ->
            []

          winner ->
            losers =
              Enum.filter(sorted, fn r ->
                r["outcome"] in @overcome_outcomes and r["extracted_at"] < winner["extracted_at"]
              end)

            if losers == [], do: [], else: [{winner, losers}]
        end
      end)

    if plans == [] do
      {:ok, %{groups: 0, superseded: 0}}
    else
      gone_ids =
        plans
        |> Enum.flat_map(fn {_w, ls} -> Enum.map(ls, & &1["principle_id"]) end)
        |> MapSet.new()

      stamped =
        Enum.flat_map(plans, fn {w, losers} ->
          stamp_retracted(
            losers,
            "overcome: #{w["source_job"]} later completed the same goal with verification evidence (#{w["principle_id"]})",
            by,
            superseded_by: w["principle_id"]
          )
        end)

      append_lines(retracted_path(), stamped)
      write_all(Enum.reject(all, &MapSet.member?(gone_ids, &1["principle_id"])))
      Enum.each(stamped, &log_retraction/1)

      Logger.info(
        "[trajectory] superseded #{length(stamped)} overcome block(s) in #{length(plans)} goal group(s)"
      )

      {:ok, %{groups: length(plans), superseded: length(stamped)}}
    end
  end

  @doc false
  def goal_snippet(%{"principle" => text}) when is_binary(text) do
    case Regex.run(@goal_lead, text) do
      [_, goal] -> goal
      _ -> nil
    end
  end

  def goal_snippet(_), do: nil

  @spec list_retracted() :: [map()]
  def list_retracted, do: read_jsonl(retracted_path())

  @spec score(map()) :: float()
  def score(%{success_count: s, use_count: u}), do: (s + 1) / (u + 2)
  def score(%{"success_count" => s, "use_count" => u}), do: (s + 1) / (u + 2)

  @spec corpus_baseline() :: float()
  def corpus_baseline, do: corpus_baseline(read_all())

  @spec corpus_baseline([map()]) :: float()
  def corpus_baseline(all) do
    {total_s, total_u} =
      all
      |> Enum.reduce({0, 0}, fn p, {s_acc, u_acc} ->
        u = a3_use(p)
        s = a3_success(p)
        if u > 0, do: {s_acc + s, u_acc + u}, else: {s_acc, u_acc}
      end)

    (total_s + 1) / (total_u + 2)
  end

  @spec credibility_score(map(), float()) :: float()
  def credibility_score(principle, baseline) do
    s = a3_success(principle)
    u = a3_use(principle)
    (s + 2 * baseline) / (u + 2)
  end

  defp a3_use(p) do
    Map.get(p, "a3_use_count") || Map.get(p, :a3_use_count) || 0
  end

  defp a3_success(p) do
    Map.get(p, "a3_success_count") || Map.get(p, :a3_success_count) || 0
  end

  @spec record_use(String.t()) :: :ok | {:error, :not_found}
  def record_use(principle_id) do
    update_principle(principle_id, fn p ->
      count = Map.get(p, "use_count", 0)
      a3_count = Map.get(p, "a3_use_count", 0)

      p
      |> Map.put("use_count", count + 1)
      |> Map.put("a3_use_count", a3_count + 1)
      |> Map.put("score", (Map.get(p, "success_count", 0) + 1) / (count + 1 + 2))
    end)
  end

  @spec record_outcome(String.t(), :success | :failure) :: :ok | {:error, :not_found}
  def record_outcome(principle_id, :success) do
    update_principle(principle_id, fn p ->
      s = Map.get(p, "success_count", 0) + 1
      u = Map.get(p, "use_count", 0)
      a3_s = Map.get(p, "a3_success_count", 0) + 1

      p
      |> Map.put("success_count", s)
      |> Map.put("a3_success_count", a3_s)
      |> Map.put("score", (s + 1) / (u + 2))
    end)
  end

  def record_outcome(_principle_id, :failure), do: :ok

  @void_ledger "voided-uses.jsonl"
  @history_since "1970-01-01T00:00:00Z"

  @spec infrastructure_halt([map()]) ::
          :llm_unavailable | :llm_timeout | :process_spawn_failed | nil
  def infrastructure_halt(turns) do
    observations = Enum.filter(turns, &(turn_field(&1, :role) == "observation"))
    last_obs = List.last(observations)

    cond do
      last_obs && turn_meta(last_obs, :tool_name) == "__llm__" ->
        case to_string(turn_meta(last_obs, :failure_class) || "") do
          "execution" -> :llm_unavailable
          "timeout" -> :llm_timeout
          _ -> nil
        end

      Enum.any?(observations, &spawn_failed_observation?/1) ->
        :process_spawn_failed

      true ->
        nil
    end
  end

  defp spawn_failed_observation?(turn) do
    error =
      case turn_field(turn, :content) do
        %{} = m -> Map.get(m, :error) || Map.get(m, "error")
        _ -> nil
      end

    Crane.Runtime.SpawnFailure.marker?(error)
  end

  @spec void_uses(String.t(), [String.t()], atom()) ::
          {:ok, %{voided: map(), missing: [String.t()]}} | {:ok, :already_voided | :disabled}
  def void_uses(job_id, principle_ids, halt) do
    cond do
      not Application.get_env(:crane, :reflexion_void_infra_halt_uses, true) ->
        {:ok, :disabled}

      MapSet.member?(voided_jobs(), job_id) ->
        {:ok, :already_voided}

      true ->
        all = read_all()
        live_ids = MapSet.new(all, & &1["principle_id"])
        carriers = merge_carriers()

        {targets, missing} =
          Enum.reduce(principle_ids, {[], []}, fn id, {t, m} ->
            case resolve_counter_row(id, live_ids, carriers, 5) do
              nil -> {t, [id | m]}
              row_id -> {[row_id | t], m}
            end
          end)

        wanted = Enum.frequencies(targets)

        {updated, voided} =
          Enum.map_reduce(all, %{}, fn p, acc ->
            case Map.get(wanted, p["principle_id"]) do
              nil ->
                {p, acc}

              n ->
                u = max((p["use_count"] || 0) - n, 0)
                a3 = p["a3_use_count"] || 0
                taken = min(n, a3)
                s = p["success_count"] || 0

                {p
                 |> Map.put("use_count", u)
                 |> Map.put("a3_use_count", a3 - taken)
                 |> Map.put("score", (s + 1) / (u + 2)),
                 if(taken > 0, do: Map.put(acc, p["principle_id"], taken), else: acc)}
            end
          end)

        if voided != %{}, do: write_all(updated)

        entry = %{
          "job_id" => job_id,
          "halt" => to_string(halt),
          "principle_ids" => principle_ids,
          "voided" => voided,
          "missing" => Enum.reverse(missing),
          "voided_at" => DateTime.utc_now() |> DateTime.to_iso8601()
        }

        append_lines(void_ledger_path(), [entry])
        log_void(job_id, entry)
        {:ok, %{voided: voided, missing: entry["missing"]}}
    end
  end

  @spec void_infra_halt_uses_from_history(keyword()) :: {:ok, map()}
  def void_infra_halt_uses_from_history(opts \\ []) do
    dir =
      Keyword.get(opts, :history_dir) ||
        Application.get_env(:crane, :context_history_path, "/tmp/crane-context-history")

    {:ok, since, _} = DateTime.from_iso8601(Keyword.get(opts, :since, @history_since))

    plan =
      Path.join(dir, "job-*.jsonl")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.flat_map(fn path -> history_void_plan(path, since) end)

    results =
      if Keyword.get(opts, :dry_run, false),
        do: [],
        else: Enum.map(plan, fn %{job_id: j, sources: s, halt: h} -> void_uses(j, s, h) end)

    {:ok,
     %{
       jobs: length(plan),
       uses: plan |> Enum.map(&length(&1.sources)) |> Enum.sum(),
       by_halt: plan |> Enum.map(& &1.halt) |> Enum.frequencies(),
       applied: Enum.count(results, &match?({:ok, %{voided: _}}, &1)),
       already_voided: Enum.count(results, &(&1 == {:ok, :already_voided})),
       plan: plan
     }}
  end

  @spec credit_history(keyword()) :: [map()]
  def credit_history(opts \\ []) do
    dir =
      Keyword.get(opts, :history_dir) ||
        Application.get_env(:crane, :context_history_path, "/tmp/crane-context-history")

    {:ok, since, _} = DateTime.from_iso8601(Keyword.get(opts, :since, @history_since))
    causes = Keyword.get(opts, :causes, %{})

    Path.join(dir, "job-*.jsonl")
    |> Path.wildcard()
    |> Enum.flat_map(fn path -> history_credit(path, since, causes) end)
    |> Enum.sort_by(& &1.injected_at)
  end

  @spec history_since() :: String.t()
  def history_since, do: @history_since

  @spec counter_row_resolver() :: (String.t() -> String.t() | nil)
  def counter_row_resolver do
    live_ids = MapSet.new(read_all(), & &1["principle_id"])
    carriers = merge_carriers()
    fn id -> resolve_counter_row(id, live_ids, carriers, 5) end
  end

  defp history_credit(path, since, causes) do
    job_id = Path.basename(path, ".jsonl")
    turns = history_turns(path)

    injected_at =
      Enum.find_value(turns, fn t ->
        if turn_field(t, :role) == "plan" and turn_meta(t, :tool_name) == "reflexion", do: t["at"]
      end)

    with at when is_binary(at) <- injected_at,
         {:ok, dt, _} <- DateTime.from_iso8601(at),
         true <- DateTime.compare(dt, since) != :lt,
         [_ | _] = sources <- injected_sources(turns) do
      halt = infrastructure_halt(turns)

      success =
        is_nil(halt) and credits_success?(Enum.map(turns, &live_turn/1), Map.get(causes, job_id))

      [%{job_id: job_id, injected_at: at, sources: sources, halt: halt, success: success}]
    else
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("trajectory_extractor.history_credit", e)
      []
  end

  @credit_meta_keys [:tool_name, :done_status, :actual_outcome, :report_verdict, :failure_class]

  defp live_turn(t) do
    content =
      case turn_field(t, :content) do
        %{} = c ->
          %{ok: turn_field(c, :ok), value: turn_field(c, :value), error: turn_field(c, :error)}

        other ->
          other
      end

    %{
      role: turn_field(t, :role),
      at: turn_field(t, :at),
      content: content,
      meta: Map.new(@credit_meta_keys, &{&1, turn_meta(t, &1)})
    }
  end

  @infra_halt_reason "minted from an infrastructure-halted job: the job ended because the LLM backend or the container did, " <>
                       "so the tools this lesson names as unreliable were never at fault. The failure itself stays on the job's " <>
                       "event stream (done, context_snapshot) and in its context history."

  @spec retract_infra_halt_principles(keyword()) :: {:ok, map()}
  def retract_infra_halt_principles(opts \\ []) do
    dir =
      Keyword.get(opts, :history_dir) ||
        Application.get_env(:crane, :context_history_path, "/tmp/crane-context-history")

    classified =
      Enum.map(read_all(), fn row ->
        jobs =
          Enum.uniq(Enum.reject([row["source_job"] | row["merged_source_jobs"] || []], &is_nil/1))

        halts = Enum.map(jobs, &history_halt(dir, &1))

        kind =
          cond do
            jobs == [] or :no_history in halts -> :no_history
            nil not in halts -> :target
            Enum.any?(halts, &(&1 != nil)) -> :mixed
            true -> :clean
          end

        {kind,
         %{
           principle_id: row["principle_id"],
           source_jobs: jobs,
           halts: halts,
           outcome: row["outcome"],
           use_count: row["use_count"] || 0,
           principle: String.slice(row["principle"] || "", 0, 160)
         }}
      end)

    pick = fn k -> for {^k, r} <- classified, do: r end
    targets = pick.(:target)
    ids = MapSet.new(targets, & &1.principle_id)

    retracted =
      if Keyword.get(opts, :dry_run, false) or targets == [] do
        0
      else
        {:ok, n} =
          retract_where(
            &MapSet.member?(ids, &1["principle_id"]),
            @infra_halt_reason,
            "outage-lesson-minting-guard",
            basis: "structural",
            evidence: ["the context history of each lesson's source job"]
          )

        n
      end

    {:ok,
     %{
       targets: targets,
       mixed: pick.(:mixed),
       no_history: pick.(:no_history),
       by_kind: classified |> Enum.map(&elem(&1, 0)) |> Enum.frequencies(),
       by_halt: targets |> Enum.flat_map(& &1.halts) |> Enum.frequencies(),
       retracted: retracted
     }}
  end

  defp history_halt(dir, job_id) do
    path = Path.join(dir, "#{job_id}.jsonl")
    if File.exists?(path), do: infrastructure_halt(history_turns(path)), else: :no_history
  rescue
    _ -> :no_history
  end

  defp history_turns(path) do
    path
    |> File.stream!()
    |> Enum.flat_map(fn line ->
      case Jason.decode(line) do
        {:ok, %{"turns" => ts}} when is_list(ts) -> ts
        _ -> []
      end
    end)
    |> Enum.sort_by(&(&1["at"] || ""))
  end

  defp history_void_plan(path, since) do
    job_id = Path.basename(path, ".jsonl")
    turns = history_turns(path)

    injected_at =
      Enum.find_value(turns, fn t ->
        if turn_field(t, :role) == "plan" and turn_meta(t, :tool_name) == "reflexion", do: t["at"]
      end)

    with at when is_binary(at) <- injected_at,
         {:ok, dt, _} <- DateTime.from_iso8601(at),
         true <- DateTime.compare(dt, since) != :lt,
         halt when not is_nil(halt) <- infrastructure_halt(turns),
         [_ | _] = sources <- injected_sources(turns) do
      [%{job_id: job_id, halt: halt, sources: sources, injected_at: at}]
    else
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("trajectory_extractor.history_void_plan", e)
      []
  end

  defp voided_jobs do
    void_ledger_path() |> read_jsonl() |> MapSet.new(& &1["job_id"])
  end

  defp void_ledger_path do
    Application.get_env(
      :crane,
      :reflexion_voided_path,
      Path.join(Path.dirname(principles_path()), @void_ledger)
    )
  end

  defp merge_carriers do
    retracted_path()
    |> read_jsonl()
    |> Enum.filter(
      &(is_binary(&1["superseded_by"]) and
          String.ends_with?(&1["retracted_reason"] || "", @merge_reason_tail))
    )
    |> Map.new(&{&1["principle_id"], &1["superseded_by"]})
  end

  defp resolve_counter_row(_id, _live, _carriers, 0), do: nil

  defp resolve_counter_row(id, live, carriers, hops) do
    cond do
      MapSet.member?(live, id) -> id
      Map.has_key?(carriers, id) -> resolve_counter_row(carriers[id], live, carriers, hops - 1)
      true -> nil
    end
  end

  defp log_void(job_id, entry) do
    Crane.EventLog.append("job:#{job_id}", "reflexion_uses_voided", entry)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp turn_field(t, key), do: Map.get(t, key) || Map.get(t, Atom.to_string(key))

  defp turn_meta(t, key) do
    case turn_field(t, :meta) do
      m when is_map(m) -> Map.get(m, key) || Map.get(m, Atom.to_string(key))
      _ -> nil
    end
  end

  @spec prune() :: {:ok, non_neg_integer()}
  def prune do
    path = principles_path()
    unless File.exists?(path), do: throw({:ok, 0})

    all = read_all()

    {kept, pruned} =
      Enum.split_with(all, fn p ->
        score(p) >= 0.3
      end)

    write_all(kept)
    {:ok, length(pruned)}
  catch
    result -> result
  end

  @spec list_all() :: [map()]
  def list_all, do: read_all()

  @spec migrate_corpus() :: {:ok, map()}
  def migrate_corpus do
    all = read_all()
    ids_backfilled = Enum.count(all, &(Map.get(&1, "principle_id") in [nil, ""]))

    with_ids = Enum.map(all, &ensure_principle_id/1)

    groups = with_ids |> Enum.group_by(&Map.get(&1, "source_job")) |> Map.values()

    merged_by_id =
      groups
      |> Enum.map(&merge_duplicate_group/1)
      |> Map.new(fn p -> {p["principle_id"], p} end)

    kept =
      with_ids
      |> Enum.map(&Map.get(merged_by_id, Map.get(&1, "principle_id")))
      |> Enum.reject(&is_nil/1)

    write_all(kept)

    {:ok,
     %{
       before: length(all),
       after: length(kept),
       discarded: length(all) - length(kept),
       ids_backfilled: ids_backfilled,
       groups_merged: Enum.count(groups, &(length(&1) > 1))
     }}
  end

  @spec retrieve(non_neg_integer()) :: [String.t()]
  def retrieve(n \\ 5) do
    retrieve_with_sources(n) |> Enum.map(& &1.principle)
  end

  @spec retrieve_with_sources(non_neg_integer()) ::
          [%{principle: String.t(), principle_id: String.t() | nil, source_job: String.t() | nil}]
  def retrieve_with_sources(n \\ 5) do
    all = read_all()

    if length(all) < @warmup_threshold do
      []
    else
      baseline = corpus_baseline(all)

      all
      |> Enum.sort_by(&credibility_score(&1, baseline), :desc)
      |> Enum.take(n)
      |> Enum.map(fn p ->
        %{
          principle: Map.get(p, "principle", ""),
          principle_id: Map.get(p, "principle_id"),
          source_job: Map.get(p, "source_job")
        }
      end)
      |> Enum.reject(&(&1.principle == ""))
    end
  end

  @spec stats() :: map()
  def stats do
    all = read_all()
    scores = Enum.map(all, &score/1)
    prune_candidates = Enum.count(scores, &(&1 < 0.3))
    avg = if scores == [], do: 0.0, else: Float.round(Enum.sum(scores) / length(scores), 4)
    past_warmup = length(all) >= @warmup_threshold
    baseline = corpus_baseline(all)
    a3_used = Enum.count(all, fn p -> a3_use(p) > 0 end)
    cred_scores = Enum.map(all, &credibility_score(&1, baseline))

    avg_cred =
      if cred_scores == [],
        do: 0.0,
        else: Float.round(Enum.sum(cred_scores) / length(cred_scores), 4)

    %{
      count: length(all),
      average_score: avg,
      prune_candidates: prune_candidates,
      warmup_threshold: @warmup_threshold,
      past_warmup: past_warmup,
      corpus_baseline: Float.round(baseline, 4),
      a3_used_count: a3_used,
      average_credibility: avg_cred
    }
  end

  @spec label_training_data(String.t()) :: {:ok, non_neg_integer()} | {:error, term()}
  def label_training_data(job_id) do
    chunks = ContextHistory.read_all_chunks(job_id)

    if chunks == [] do
      {:error, :no_history}
    else
      turns =
        chunks
        |> Enum.sort_by(& &1["step_range"])
        |> Enum.flat_map(& &1["turns"])

      examples = build_training_examples(job_id, turns)
      count = length(examples)

      case append_training_examples(examples) do
        :ok ->
          Logger.info("[trajectory] #{job_id}: #{count} training examples labeled")
          {:ok, count}

        {:error, reason} ->
          Logger.warning(
            "[trajectory] #{job_id}: training label write failed: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  @spec training_stats() :: map()
  def training_stats do
    path = training_data_path()
    unless File.exists?(path), do: throw(%{total: 0})

    all =
      path
      |> File.stream!()
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&Jason.decode!/1)

    by_adapter = Enum.frequencies_by(all, & &1["adapter_type"])
    by_label = Enum.frequencies_by(all, & &1["label"])
    by_tool = Enum.frequencies_by(all, & &1["tool"])

    %{
      total: length(all),
      by_adapter_type: by_adapter,
      by_label: by_label,
      by_tool: by_tool,
      unique_jobs: all |> Enum.map(& &1["job_id"]) |> Enum.uniq() |> length()
    }
  catch
    result -> result
  end

  @spec export_training_data(keyword()) :: [map()]
  def export_training_data(opts \\ []) do
    path = training_data_path()
    unless File.exists?(path), do: throw([])

    adapter_type = Keyword.get(opts, :adapter_type)
    label = Keyword.get(opts, :label)
    min_step = Keyword.get(opts, :min_step, 0)

    path
    |> File.stream!()
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(fn ex ->
      (is_nil(adapter_type) or ex["adapter_type"] == to_string(adapter_type)) and
        (is_nil(label) or ex["label"] == to_string(label)) and
        (ex["step"] || 0) >= min_step
    end)
  catch
    result -> result
  end

  @spec backfill_training_data() :: {:ok, non_neg_integer()}
  def backfill_training_data do
    base = Application.get_env(:crane, :context_history_path, "/tmp/crane-context-history")

    job_ids =
      if File.exists?(base) do
        base
        |> File.ls!()
        |> Enum.filter(&String.ends_with?(&1, ".jsonl"))
        |> Enum.map(&String.replace_trailing(&1, ".jsonl", ""))
      else
        []
      end

    path = training_data_path()
    File.rm(path)

    total =
      Enum.reduce(job_ids, 0, fn job_id, acc ->
        case label_training_data(job_id) do
          {:ok, count} -> acc + count
          {:error, _} -> acc
        end
      end)

    Logger.info("[trajectory] backfill complete: #{total} examples from #{length(job_ids)} jobs")
    {:ok, total}
  end

  @spec abstract_state(String.t()) :: {:ok, map()} | {:error, :no_context}
  def abstract_state(job_id) do
    turns = ContextBuffer.get(job_id)

    if turns == [] do
      {:error, :no_context}
    else
      observations = Enum.filter(turns, &(&1.role == "observation"))
      tool_calls = Enum.filter(turns, &(&1.role == "tool_call"))

      abstract_tools =
        tool_calls
        |> Enum.map(& &1.meta[:tool_name])
        |> Enum.reject(&is_nil/1)
        |> Enum.reject(&(&1 == "__llm__"))
        |> Enum.uniq()

      failure_classes =
        observations
        |> Enum.map(& &1.meta[:failure_class])
        |> Enum.reject(&is_nil/1)
        |> Enum.map(&to_string/1)
        |> Enum.uniq()

      success? = Enum.any?(observations, &clean_done?/1)
      salvaged? = Enum.any?(observations, &salvaged_done?/1)

      halted? =
        Enum.any?(observations, fn t ->
          match?(%{halt_reason: _}, t.content)
        end)

      outcome =
        cond do
          success? -> "success"
          salvaged? -> "salvaged"
          halted? -> "halted"
          failure_classes != [] -> "failure"
          true -> "neutral"
        end

      step_count =
        tool_calls
        |> Enum.map(& &1.meta[:step])
        |> Enum.reject(&is_nil/1)
        |> Enum.reduce(0, &max/2)

      {:ok,
       %{
         job_id: job_id,
         abstract_tools: abstract_tools,
         step_count: step_count,
         outcome: outcome,
         failure_classes: failure_classes,
         extracted_at: DateTime.utc_now() |> DateTime.to_iso8601()
       }}
    end
  end

  @spec record_abstract_state(String.t()) :: {:ok, map()} | {:error, term()}
  def record_abstract_state(job_id) do
    case abstract_state(job_id) do
      {:ok, state} ->
        case append_abstract_state(state) do
          :ok -> {:ok, state}
          {:error, reason} -> {:error, reason}
        end

      {:error, _} = err ->
        err
    end
  end

  @spec list_abstract_states() :: [map()]
  def list_abstract_states, do: read_abstract_states()

  @spec append_from_reflexion(String.t(), map()) :: {:ok, map()} | {:error, term()}
  def append_from_reflexion(job_id, lesson) do
    goal = Map.get(lesson, :goal)

    if is_nil(goal) or String.trim(goal) == "" do
      {:error, :missing_goal}
    else
      principle = build_reflexion_principle(job_id, lesson)

      case append_principle(principle) do
        :ok ->
          Logger.info("[trajectory] #{job_id} reflexion-exhaustion principle appended")
          {:ok, principle}

        {:error, reason} ->
          Logger.warning(
            "[trajectory] #{job_id} failed to write reflexion principle: #{inspect(reason)}"
          )

          {:error, reason}
      end
    end
  end

  defp build_reflexion_principle(job_id, lesson) do
    actor = Map.get(lesson, :actor_id) || "generic"
    domain = Map.get(lesson, :eval_domain) || "unknown"
    attempts = Map.get(lesson, :attempt_number)
    score = Map.get(lesson, :score)
    assessment = Map.get(lesson, :assessment) || ""
    suggestions = Map.get(lesson, :suggestions) || ""
    goal = Map.get(lesson, :goal)

    principle_text =
      "For tasks like '#{truncate(goal, 60)}', actor '#{actor}' exhausted #{attempts || "its"} " <>
        "attempt(s) against '#{domain}' without clearing the score threshold" <>
        score_suffix(score) <> assessment_suffix(assessment) <> suggestions_suffix(suggestions)

    extracted_at = DateTime.utc_now() |> DateTime.to_iso8601()

    %{
      principle_id: new_principle_id(job_id, extracted_at),
      principle: principle_text,
      triples: [%{subject: actor, predicate: "exhausted_on", object: domain}],
      use_count: 0,
      success_count: 0,
      score: 0.5,
      a3_use_count: 0,
      a3_success_count: 0,
      source_job: job_id,
      actor_id: Map.get(lesson, :actor_id),
      failure_causes: ["reflexion_exhausted"],
      outcome: "failure",
      origin: "reflexion_exhausted",
      extracted_at: extracted_at
    }
    |> Map.merge(Crane.Context.Provenance.stamp(job_id))
  end

  defp score_suffix(score) when is_number(score),
    do: " (best score #{Float.round(score * 1.0, 2)})"

  defp score_suffix(_), do: ""

  defp assessment_suffix(""), do: ""
  defp assessment_suffix(text), do: ". Evaluator: #{truncate(text, 200)}"

  defp suggestions_suffix(""), do: ""
  defp suggestions_suffix(text), do: " Suggestions: #{truncate(text, 200)}"

  defp build_training_examples(job_id, turns) do
    turns
    |> Enum.with_index()
    |> Enum.filter(fn {turn, _idx} -> turn["role"] == "tool_call" end)
    |> Enum.flat_map(fn {tool_turn, idx} ->
      tool_meta = tool_turn["meta"] || %{}
      tool_name = tool_meta["tool_name"]
      step = tool_meta["step"] || 0

      if tool_name == "__llm__" do
        []
      else
        observation = Enum.at(turns, idx + 1)
        outcome = classify_outcome(observation)

        preceding =
          turns
          |> Enum.take(idx)
          |> Enum.filter(fn t -> t["role"] == "observation" end)
          |> Enum.take(-3)

        context_messages =
          Enum.map(preceding, fn obs ->
            %{"role" => "user", "content" => format_observation(obs)}
          end)

        {parsed_tool, parsed_params} = parse_tool_call(tool_turn["content"])

        tool_sel = %{
          "adapter_type" => "tool_selection",
          "label" => outcome,
          "job_id" => job_id,
          "step" => step,
          "tool" => tool_name,
          "messages" =>
            context_messages ++
              [
                %{"role" => "assistant", "content" => parsed_tool}
              ]
        }

        arg_gen = %{
          "adapter_type" => "argument_generation",
          "label" => outcome,
          "job_id" => job_id,
          "step" => step,
          "tool" => tool_name,
          "messages" =>
            context_messages ++
              [
                %{
                  "role" => "assistant",
                  "content" => format_tool_with_params(parsed_tool, parsed_params)
                }
              ]
        }

        [tool_sel, arg_gen]
      end
    end)
  end

  defp classify_outcome(nil), do: "unknown"

  defp classify_outcome(%{"meta" => meta}) do
    cond do
      meta["failure_class"] != nil -> "negative"
      meta["actual_outcome"] == "success" -> "positive"
      meta["actual_outcome"] == "auto_done_repeat" -> "salvaged"
      true -> "neutral"
    end
  end

  defp classify_outcome(_), do: "unknown"

  defp format_observation(%{"content" => content}) when is_map(content) do
    case content do
      %{"ok" => true, "value" => v} -> Jason.encode!(v)
      %{"ok" => false, "error" => e} -> "ERROR: #{inspect(e)}"
      other -> Jason.encode!(other)
    end
  end

  defp format_observation(%{"content" => content}) when is_binary(content), do: content
  defp format_observation(_), do: ""

  defp parse_tool_call(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{"tool" => tool, "params" => params}} -> {tool, params}
      {:ok, %{"tool" => tool}} -> {tool, %{}}
      _ -> {"unknown", %{}}
    end
  end

  defp parse_tool_call(_), do: {"unknown", %{}}

  defp format_tool_with_params(tool, params) do
    Jason.encode!(%{"tool" => tool, "params" => params})
  end

  defp training_data_path do
    Application.get_env(:crane, :training_data_path, @training_path)
  end

  defp abstract_state_path do
    Application.get_env(:crane, :abstract_state_path, @abstract_state_path)
  end

  defp read_abstract_states do
    path = abstract_state_path()

    if File.exists?(path) do
      path
      |> File.stream!()
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&Jason.decode!/1)
    else
      []
    end
  end

  defp append_abstract_state(state) do
    path = abstract_state_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"
    line = Jason.encode!(state) <> "\n"

    try do
      existing = if File.exists?(path), do: File.read!(path), else: ""
      File.write!(tmp_path, existing <> line)
      File.rename!(tmp_path, path)
      :ok
    rescue
      e ->
        File.rm(tmp_path)
        {:error, Exception.message(e)}
    end
  end

  defp append_training_examples([]), do: :ok

  defp append_training_examples(examples) do
    path = training_data_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"
    new_lines = Enum.map_join(examples, "", fn ex -> Jason.encode!(ex) <> "\n" end)

    try do
      existing = if File.exists?(path), do: File.read!(path), else: ""
      File.write!(tmp_path, existing <> new_lines)
      File.rename!(tmp_path, path)
      :ok
    rescue
      e ->
        File.rm(tmp_path)
        {:error, Exception.message(e)}
    end
  end

  defp done_result_text(observations) do
    observations
    |> Enum.reverse()
    |> Enum.find(&(&1.meta[:tool_name] == "done"))
    |> case do
      %{content: %{value: %{"result" => r}}} when is_binary(r) -> r
      %{content: %{value: %{result: r}}} when is_binary(r) -> r
      %{content: %{value: v}} when is_binary(v) -> v
      _ -> ""
    end
    |> Crane.SourceClaims.strip()
  end

  defp salvaged_done?(t) do
    t.meta[:tool_name] == "done" and t.meta[:actual_outcome] == "auto_done_repeat"
  end

  defp clean_done?(t) do
    t.meta[:tool_name] == "done" and match?(%{ok: true}, t.content) and
      not salvaged_done?(t)
  end

  defp verification_cause(job_id) do
    case ContextBuffer.get_job_meta(job_id) do
      %{verification: %{evidence: :none, evidence_cause: cause}} -> cause
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp done_status(observations) do
    observations
    |> Enum.reverse()
    |> Enum.find(&(&1.meta[:tool_name] == "done"))
    |> case do
      %{meta: meta} -> Map.get(meta, :done_status) || DoneStatus.unstated()
      _ -> DoneStatus.unstated()
    end
  end

  defp unverified?(cause), do: cause == :behavioral
  defp unverifiable?(cause), do: cause == :structural

  defp report_verdict(observations) do
    observations
    |> Enum.reverse()
    |> Enum.find(&clean_done?/1)
    |> case do
      %{meta: meta} -> Map.get(meta, :report_verdict)
      _ -> nil
    end
  end

  defp report_evidence(observations) do
    observations
    |> Enum.reverse()
    |> Enum.find(&clean_done?/1)
    |> case do
      %{meta: meta} -> Map.get(meta, :report_evidence) || []
      _ -> []
    end
  end

  defp record_injected_outcomes(job_id, turns, cause) do
    sources = injected_sources(turns)
    success? = credits_success?(turns, cause)

    halt = infrastructure_halt(turns)

    Crane.Priors.Evidence.record_exposures(
      job_id,
      injected_prior_sources(turns),
      cond do
        halt != nil -> :halt
        success? -> :success
        true -> :not_success
      end
    )

    cond do
      sources == [] -> :ok
      halt != nil -> void_uses(job_id, sources, halt)
      success? -> Enum.each(sources, fn s -> record_outcome(s, :success) end)
      true -> :ok
    end

    :ok
  end

  @spec credits_success?([map()], atom() | nil) :: boolean()
  def credits_success?(turns, cause) do
    observations = Enum.filter(turns, &(&1.role == "observation"))

    DoneStatus.claims_completion?(done_status(observations)) and
      not unverified?(cause) and not unverifiable?(cause) and
      report_verdict(observations) != "contradicted" and
      Enum.any?(observations, &clean_done?/1)
  end

  defp injected_sources(turns) do
    turns
    |> Enum.filter(fn t ->
      turn_field(t, :role) == "plan" and turn_meta(t, :tool_name) == "reflexion"
    end)
    |> Enum.flat_map(fn t -> turn_meta(t, :principle_sources) || [] end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp injected_prior_sources(turns) do
    turns
    |> Enum.filter(fn t ->
      turn_field(t, :role) == "plan" and turn_meta(t, :tool_name) == "priors"
    end)
    |> Enum.flat_map(fn t -> turn_meta(t, :prior_sources) || [] end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp no_tool_lesson?(%{outcome: "neutral"}), do: true

  defp no_tool_lesson?(%{tools: tools, outcome: outcome}) do
    tools -- ["done"] == [] and
      outcome in [
        "success",
        "failure",
        "neutral",
        "unverified",
        "unverifiable",
        "blocked",
        "partial",
        "contradicted"
      ]
  end

  defp build_principle(job_id, turns, cause) do
    observations = Enum.filter(turns, &(&1.role == "observation"))
    tool_calls = Enum.filter(turns, &(&1.role == "tool_call"))

    tools_used =
      tool_calls
      |> Enum.map(& &1.meta[:tool_name])
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&(&1 == "__llm__"))

    failure_classes =
      observations
      |> Enum.map(& &1.meta[:failure_class])
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    done_clean? = Enum.any?(observations, &clean_done?/1)
    status = done_status(observations)
    contradicted? = done_clean? and report_verdict(observations) == "contradicted"
    contradiction = report_evidence(observations)
    claimed? = done_clean? and DoneStatus.claims_completion?(status)
    blocked? = done_clean? and status == "blocked"
    partial? = done_clean? and status == "partial"
    unverified? = claimed? and unverified?(cause)
    unverifiable? = claimed? and unverifiable?(cause)
    success? = claimed? and not unverified? and not unverifiable? and not contradicted?
    salvaged? = Enum.any?(observations, &salvaged_done?/1)
    done_result = done_result_text(observations)

    halted? =
      Enum.any?(observations, fn t ->
        match?(%{halt_reason: _}, t.content)
      end)

    goal = extract_goal(job_id, turns)

    principle_text =
      cond do
        contradicted? and length(tools_used) > 0 ->
          tool_seq = Enum.uniq(tools_used) |> Enum.join(" -> ")

          "For tasks like '#{truncate(goal, 60)}', a previous attempt (sequence #{tool_seq}) " <>
            "ended with the actor reporting it could not complete: '#{truncate(done_result, 120)}' — " <>
            "but that job's own record contradicts the report (#{Enum.join(contradiction, "; ")}). " <>
            "The stated block was false: do not repeat it; use the tool and report what it does"

        success? and length(tools_used) > 0 ->
          tool_seq = Enum.uniq(tools_used) |> Enum.join(" -> ")
          "For tasks like '#{truncate(goal, 60)}', the sequence #{tool_seq} leads to success"

        salvaged? ->
          tool_seq = Enum.uniq(tools_used) |> Enum.join(" -> ")

          "For tasks like '#{truncate(goal, 60)}', the sequence #{tool_seq} " <>
            "looped and was halted by the repeat guard; the result was salvaged, " <>
            "not a confirmed completion"

        unverified? and length(tools_used) > 0 ->
          tool_seq = Enum.uniq(tools_used) |> Enum.join(" -> ")

          "For tasks like '#{truncate(goal, 60)}', the sequence #{tool_seq} ended by " <>
            "calling done while the verification gate found no fresh evidence that the " <>
            "task was actually finished; this is a claim of completion, not a confirmed one"

        unverifiable? and length(tools_used) > 0 ->
          tool_seq = Enum.uniq(tools_used) |> Enum.join(" -> ")

          "For tasks like '#{truncate(goal, 60)}', the sequence #{tool_seq} ended by " <>
            "calling done with a claim of completion that could not be checked on that " <>
            "channel (no verification tool is reachable there); treat it as unconfirmed, " <>
            "not as a working recipe"

        blocked? and length(tools_used) > 0 ->
          tool_seq = Enum.uniq(tools_used) |> Enum.join(" -> ")

          "For tasks like '#{truncate(goal, 60)}', a previous attempt (sequence #{tool_seq}) " <>
            "ended with the actor #{@blocked_quote_lead}#{truncate(done_result, 120)}'. " <>
            "Check whether that still holds before repeating the conclusion"

        partial? and length(tools_used) > 0 ->
          tool_seq = Enum.uniq(tools_used) |> Enum.join(" -> ")

          "For tasks like '#{truncate(goal, 60)}', the sequence #{tool_seq} finished only " <>
            "part of the task; #{@partial_quote_lead}#{truncate(done_result, 120)}'. Start " <>
            "from what was left undone"

        not success? and failure_classes != [] ->
          "When encountering #{Enum.join(failure_classes, ", ")} failures, " <>
            "the tools #{Enum.join(Enum.uniq(tools_used), ", ")} may be unreliable for '#{truncate(goal, 40)}'"

        halted? ->
          "Task '#{truncate(goal, 60)}' exhausted budget; consider simpler tool sequences"

        true ->
          "Job #{job_id} completed with tools: #{Enum.join(Enum.uniq(tools_used), ", ")}"
      end

    outcome =
      cond do
        contradicted? -> "contradicted"
        success? -> "success"
        salvaged? -> "salvaged"
        blocked? -> "blocked"
        partial? -> "partial"
        unverified? -> "unverified"
        unverifiable? -> "unverifiable"
        halted? -> "halted"
        failure_classes != [] -> "failure"
        true -> "neutral"
      end

    triples = build_triples(tools_used, failure_classes, outcome)

    extracted_at = DateTime.utc_now() |> DateTime.to_iso8601()

    %{
      principle_id: new_principle_id(job_id, extracted_at),
      principle: principle_text,
      triples: triples,
      use_count: 0,
      success_count: 0,
      score: 0.5,
      a3_use_count: 0,
      a3_success_count: 0,
      source_job: job_id,
      tools: Enum.uniq(tools_used),
      actor_id: job_actor_id(job_id),
      failure_causes: failure_classes,
      outcome: outcome,
      done_status: status,
      report_verdict: report_verdict(observations),
      report_evidence: contradiction,
      origin: "job_extraction",
      extracted_at: extracted_at
    }
    |> Map.merge(Crane.Context.Provenance.stamp(job_id))
  end

  defp build_triples(tools_used, failure_classes, outcome) do
    tool_triples =
      tools_used
      |> Enum.uniq()
      |> Enum.map(fn tool ->
        %{subject: tool, predicate: "produced", object: outcome}
      end)

    failure_triples =
      failure_classes
      |> Enum.map(fn fc ->
        %{subject: "job", predicate: "encountered", object: fc}
      end)

    Enum.take(tool_triples ++ failure_triples, 10)
  end

  defp extract_goal(job_id, turns) do
    case ContextBuffer.get_job_meta(job_id) do
      %{dialogue: true, goal: goal} when is_binary(goal) ->
        case Crane.Channels.Intake.original_message(goal) do
          "" -> extract_goal(turns)
          message -> message
        end

      _ ->
        extract_goal(turns)
    end
  rescue
    _ -> extract_goal(turns)
  catch
    :exit, _ -> extract_goal(turns)
  end

  defp extract_goal(turns) do
    case Enum.find(turns, &(&1.role == "tool_call")) do
      %{content: content} when is_binary(content) ->
        case Jason.decode(content) do
          {:ok, %{"thought" => t}} when is_binary(t) -> t
          _ -> "unknown"
        end

      _ ->
        "unknown"
    end
  end

  @doc false
  def truncate(str, max) do
    if String.length(str) <= max, do: str, else: String.slice(str, 0, max) <> "..."
  end

  @doc false
  def principles_path do
    Application.get_env(:crane, :reflexion_path, @default_path)
  end

  defp retracted_path do
    Application.get_env(
      :crane,
      :reflexion_retracted_path,
      Path.join(Path.dirname(principles_path()), "retracted.jsonl")
    )
  end

  defp read_all, do: read_jsonl(principles_path())

  defp read_jsonl(path) do
    if File.exists?(path) do
      path
      |> File.stream!()
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.map(&Jason.decode!/1)
    else
      []
    end
  end

  defp append_lines(path, rows) do
    File.mkdir_p!(Path.dirname(path))
    tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"
    existing = if File.exists?(path), do: File.read!(path), else: ""
    File.write!(tmp_path, existing <> Enum.map_join(rows, "", &(Jason.encode!(&1) <> "\n")))
    File.rename!(tmp_path, path)
  end

  defp append_principle(principle) do
    path = principles_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"
    line = Jason.encode!(principle) <> "\n"

    try do
      existing = if File.exists?(path), do: File.read!(path), else: ""
      File.write!(tmp_path, existing <> line)
      File.rename!(tmp_path, path)
      :ok
    rescue
      e ->
        File.rm(tmp_path)
        {:error, Exception.message(e)}
    end
  end

  defp write_all(principles) do
    path = principles_path()
    dir = Path.dirname(path)
    File.mkdir_p!(dir)

    tmp_path = path <> ".tmp.#{System.unique_integer([:positive])}"
    content = Enum.map_join(principles, "", fn p -> Jason.encode!(p) <> "\n" end)

    File.write!(tmp_path, content)
    File.rename!(tmp_path, path)
  end

  defp update_principle(principle_id, update_fn) do
    all = read_all()

    case Enum.find_index(all, &(&1["principle_id"] == principle_id)) do
      nil ->
        {:error, :not_found}

      idx ->
        updated = List.update_at(all, idx, update_fn)
        write_all(updated)
        :ok
    end
  end

  defp new_principle_id(source_job, extracted_at) do
    digest =
      :crypto.hash(:sha256, "#{source_job}|#{extracted_at}") |> Base.encode16(case: :lower)

    "principle-" <> binary_part(digest, 0, 16)
  end

  defp ensure_principle_id(p) do
    case Map.get(p, "principle_id") do
      id when is_binary(id) and id != "" ->
        p

      _ ->
        Map.put(
          p,
          "principle_id",
          new_principle_id(Map.get(p, "source_job"), Map.get(p, "extracted_at"))
        )
    end
  end

  @degenerate_principle ~r/^Job \S+ completed with tools:/

  defp degenerate?(p), do: Regex.match?(@degenerate_principle, Map.get(p, "principle") || "")

  defp merge_duplicate_group([single]), do: single

  defp merge_duplicate_group(rows) do
    survivor =
      case Enum.reject(rows, &degenerate?/1) do
        [] -> List.last(rows)
        real -> List.last(real)
      end

    uses = Enum.sum(Enum.map(rows, &(Map.get(&1, "use_count") || 0)))
    successes = Enum.sum(Enum.map(rows, &(Map.get(&1, "success_count") || 0)))

    survivor
    |> Map.put("use_count", uses)
    |> Map.put("success_count", successes)
    |> Map.put("score", (successes + 1) / (uses + 2))
  end

  defp job_actor_id(job_id) do
    ContextBuffer.get_job_meta(job_id)[:actor_id]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end
end
