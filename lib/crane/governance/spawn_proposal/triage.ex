# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.SpawnProposal.Triage do
  @moduledoc """
  Triage of capability gaps raised by spawn proposals. It selects gap clusters that are due
  for review, launches one triage job per cluster with a goal built from the gap record, its
  pre-check, and recent builds, and tracks each job in an ETS memo table. It then reads the
  job's result text as a verdict and routes it. The goal given to the job states that the
  verdict only picks a remedy kind, and the runtime routes it.
  - mode/0 and creation?/0 read the spawn triage mode and creation settings.
  - candidates/1 selects due clusters that were not triaged inside the window and are not
    halted.
  - launch/2 enqueues a triage job for one record and records it in the memo.
  - job_payload/3 and goal/3 build the job's payload and goal text.
  - read_verdict/3 and route/2 interpret the job's result and dispatch it.
  """

  require Logger

  alias Crane.{ContextBuffer, EventLog}
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.SpawnProposal
  alias Crane.Needs.{GapName, SpawnPolicy}

  @stream "governance:gap_triage"
  @actor "gap-triage"
  @remedies ~w(naming tool_gap staffing role_gap noise)
  @explicit ~w(request specialist_gap board_class)
  @findings ~w(not_checked not_found absent)
  @max_builds 12
  @usage_scan 1500
  @current_jobs 3
  @current_events 500
  @max_steps 12
  @max_per_tick 1
  @min_occasions 1
  @window_days 7
  @job_timeout_s 2 * 3600
  @memo :crane_gap_triage_memo
  @id_format ~r/^[a-z0-9][a-z0-9-]{0,62}$/

  @spec mode() :: :off | :observe | :enact
  def mode do
    case Application.get_env(:crane, :spawn_triage_mode, :observe) do
      m when m in [:off, :observe, :enact] -> m
      "enact" -> :enact
      "off" -> :off
      _ -> :observe
    end
  end

  @spec creation?() :: boolean()
  def creation?, do: Application.get_env(:crane, :spawn_triage_creation, false) == true

  def actor, do: Application.get_env(:crane, :spawn_triage_actor, @actor)

  def naming_route do
    case Application.get_env(:crane, :spawn_triage_naming_route, :off) do
      m when m in [:off, :enact] -> m
      "enact" -> :enact
      _ -> :off
    end
  end

  def min_occasions, do: Application.get_env(:crane, :spawn_triage_min_occasions, @min_occasions)

  def window_days, do: Application.get_env(:crane, :spawn_triage_window_days, @window_days)

  def remedies, do: @remedies

  def stream, do: @stream

  @spec candidates(keyword()) :: [map()]
  def candidates(opts \\ []) do
    clusters = Keyword.get_lazy(opts, :clusters, fn -> SpawnPolicy.clusters() end)
    triaged_fn = Keyword.get(opts, :triaged, &last_triaged/1)
    cutoff = DateTime.add(DateTime.utc_now(), -window_days() * 86_400, :second)

    clusters
    |> Enum.filter(&due_reason/1)
    |> Enum.reject(fn c ->
      case triaged_fn.(c.key) do
        %DateTime{} = at -> DateTime.compare(at, cutoff) != :lt
        _ -> false
      end
    end)
    |> Enum.reject(&(halted_until(&1.key) != nil))
  rescue
    e ->
      Crane.FailSoft.record("triage.candidates", e)
      []
  end

  @spec due_reason(map()) :: String.t() | nil
  def due_reason(c) when is_map(c) do
    explicit = c |> Map.get(:sources, %{}) |> Map.keys() |> Enum.find(&(&1 in @explicit))

    cond do
      is_binary(explicit) -> "explicit:" <> explicit
      (c[:occasions] || 0) >= min_occasions() -> "occasions"
      true -> nil
    end
  end

  def due_reason(_), do: nil

  @spec launch(map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def launch(%{key: key} = record, opts \\ []) do
    ensure_memo()
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)
    enqueue_fn = Keyword.get(opts, :enqueue_fn, &enqueue/1)

    with :ok <-
           if(soul_fn.(actor()) == nil, do: {:error, {:no_triage_actor, actor()}}, else: :ok),
         :ok <-
           (case halted_until(key) do
              nil -> :ok
              until -> {:error, {:halted_recently, DateTime.to_iso8601(until)}}
            end),
         pre =
           Keyword.get_lazy(opts, :pre_check, fn ->
             SpawnProposal.pre_check(record.need, source: :triage, on_file: record, record: false)
           end),
         record =
           Map.put(
             record,
             :builds,
             Keyword.get_lazy(opts, :builds, fn -> recent_builds(record, opts) end)
           ),
         prior = rerun_of(key),
         payload =
           Keyword.get(opts, :rerun_fn, &Crane.Improvement.RoutineTier.rerun_payload/2).(
             job_payload(record, pre, opts),
             prior
           ),
         {:ok, job_id} <- enqueue_fn.(payload) do
      if prior, do: :ets.insert(@memo, {{:once, {:retry, key}}, true})
      now = DateTime.utc_now()

      :ets.insert(
        @memo,
        {{:job, key}, %{job: job_id, since: now, record: slim(record), pre: slim_pre(pre)}}
      )

      :ets.insert(@memo, {{:triaged, key}, now})

      emit("gap_triage_launched", %{
        key: key,
        need: record.need,
        job_id: job_id,
        due: Keyword.get(opts, :due, due_reason(record)),
        occasions: record[:occasions],
        jobs: record[:jobs],
        sources: record[:sources],
        pre_check: slim_pre(pre),
        mode: to_string(mode())
      })

      Logger.info(
        "[gap-triage] #{key}: triage job #{job_id} launched (#{Keyword.get(opts, :due, due_reason(record))})"
      )

      unless Keyword.get(opts, :follow, true) == false,
        do: spawn(fn -> follow(key, job_id, opts) end)

      {:ok, job_id}
    else
      {:error, _} = err -> err
      other -> {:error, other}
    end
  rescue
    e -> {:error, {:raised, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec job_payload(map(), map(), keyword()) :: map()
  def job_payload(record, pre, opts \\ []) do
    channel = Application.get_env(:crane, :spawn_triage_channel, "curiosity_loop")

    %{
      "goal" => goal(record, pre, opts),
      "max_steps" => @max_steps,
      "channel" => channel,
      "actor_id" => actor(),
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: channel},
      "routing_profile" => "stronger",
      "gap_triage" => %{"key" => record.key, "need" => record.need}
    }
  end

  @doc false
  def goal(record, pre, opts \\ []) do
    goal_fn = Keyword.get(opts, :goal_fn, &SpawnPolicy.durable_goal/1)
    jobs = record |> Map.get(:job_ids, []) |> Enum.take(5)
    job_sources = Map.get(record, :job_sources, %{})

    asks =
      jobs
      |> Enum.take(3)
      |> Enum.map(fn j ->
        ask = goal_fn.(j)

        "  - #{j} (#{Map.get(job_sources, j, "find_capability")}): " <>
          if(is_binary(ask),
            do: inspect(String.slice(ask, 0, 300)),
            else: "(its ask is no longer on record)"
          )
      end)

    sources =
      record
      |> Map.get(:sources, %{})
      |> Enum.map_join(", ", fn {s, n} -> "#{s} ×#{n} (#{source_gloss(s)})" end)

    request = request_form(record.key)

    """
    GAP TRIAGE. A capability gap is on file. Decide what KIND of remedy it needs. You decide nothing \
    else, and nothing you write creates, admits or changes anything: the runtime routes your verdict, \
    and a person or a later stage acts on it.

    The record (key #{record.key}):
      need: "#{record.need}"; also filed as: #{record |> Map.get(:spellings, []) |> Enum.take(6) |> Enum.join(", ")}
      seen: #{record[:jobs] || 0} job(s), #{record[:occasions] || 0} occasion(s), #{record[:conversations] || 0} conversation(s), #{record[:first_seen]} → #{record[:last_seen]}
      sources: #{if sources == "", do: "find_capability (a lookup miss)", else: sources}
      deterministic pre-check (a first filter, not a verdict): #{pre_line(pre)}#{if request, do: "\n  an explicit request's form: " <> String.slice(Jason.encode!(request), 0, 900), else: ""}
    The source jobs, with what each was asked (read them with job_record action=get job_id=<id> to see what the job then did):
    #{if asks == [], do: "  (none on record)", else: Enum.join(asks, "\n")}
    Built since the first ask and registered in NO directory (drafts under script-drafts/, and script_publish \
    calls — a refused publish still names its draft; find_capability cannot see any of these):
    #{render_builds(Map.get(record, :builds))}

    The five remedies — pick exactly one:
      naming — something that exists already does this; the asker used another name (a model, \
    tool or actor id, a parameter value). Also naming: ONE existing tool answers the need when it is called — \
    listing actors (find_capability, introspect), a job's status or result (job_record), a count over the store \
    (event_stats). Put the existing id in "holder".
      tool_gap — the work needs a TOOL, library or service crane does not have (e.g. no tool could query \
    the event store — the remedy was the event_stats tool; no library could open a PDF). A soul cannot \
    supply code. Put what is missing in "missing".
      staffing — an actor that declares this exists but is shadow and unroutable. Put its id in "holder".
      role_gap — a recurring KIND OF WORK nobody owns: several steps of judgement no single tool performs, which \
    jobs were dispatched to do (or someone asked for) and did badly or not at all, and which an agent could do \
    TODAY with tools that already exist if it had a role and a method (e.g. nobody closed board items → \
    board-closer; nobody read the records when the operator asked "did it happen" → investigator). A thing \
    one tool call does is never a role. Only this remedy leads to a new actor.
      noise — not a need: a job id, a data question, a probe, a typo, a sentence.
    How to tell tool_gap from role_gap: list the steps the work takes and the EXISTING tool for each. If any \
    step has no existing tool, it is a tool_gap, however much it looks like a role — a new actor without the \
    tool fails exactly as the generic agent did. The runtime checks every tool you name in a role_gap draft.

    TODAY's directory decides, not the jobs. The jobs are the past — weeks old, some of them — and what they \
    could not find may have been built since. find_capability is the present: an entry it lists EXISTS, \
    including a tool this channel "does not permit without a mandate". You are \
    read-only; the actor that would do the work runs on its own channel. Something that exists under another \
    name is naming, never a gap.

    Method (#{@max_steps} steps, READ ONLY — do not delegate, evaluate, render, send or file anything):
    0. First check the capability's CURRENT state (find_capability, and the pre-check above is the runtime's read of it today); if it works now, say so on the current: line, and write what the record shows in the past tense.
    1. Read up to 3 of the source jobs with job_record: what was asked, what tool was looked for, what the job did next.
    2. Check the directory: find_capability for the need, and for each tool you would name.
    3. Decide. "noise" and "naming" are findings, not failures.
    4. Classify WHY it was missing — one of three:
      not_checked — it existed and was reachable by the asker under some name when the job asked; the job, \
    or the seam that refused it, did not look, or looked wrongly (find_capability not called, a near name \
    not tried, a tool on this channel left untried). Fix the CHECK.
      not_found — it exists somewhere, but not where or as the asker could reach it: a file staged but not \
    deployed, a shadow actor not admitted, a tool not permitted on that channel, something built only AFTER \
    the job asked — including a draft or an attempted publish listed under "Built since the first ask" above: \
    put its path in holder. Fix the REGISTRATION (publish it); never say absent for a thing that was built.
      absent — no form of it exists anywhere (tool_gap, role_gap). It has to be created.
    Use the source jobs' times: what exists today may not have existed when they asked.

    Then call done with status "success" and put the verdict IN the result parameter, as plain lines — \
    the word VERDICT on its own line, then one "field: value" per line (no JSON):
    VERDICT
    remedy: <one of the five>
    confidence: <high | medium | low>
    reason: <one sentence>
    evidence: <a job id from the record> — <what you read in it>   (one line per job you read)
    holder: <naming or staffing: the existing tool or actor id>
    missing: <tool_gap: what nobody has>
    finding: <not_checked | not_found | absent — step 4; noise needs none>
    current: <works_now | still_missing — step 0>
    For role_gap only, also:
    draft_actor_id: <a kebab-case id that does not exist>
    draft_purpose: <one or two sentences>
    draft_role: <ONE line, what the new actor does, as a "who does what" list reads it>
    step: <what is done> => <the existing tool or actor id that does it>   (one line per step)
    acceptance_goal: <one small, real task the new actor must do>
    acceptance_expect: <a phrase of at most 8 words a passing answer contains>
    """
    |> String.trim()
  end

  defp source_gloss("find_capability"), do: "a lookup miss: what a model TYPED"
  defp source_gloss("delegate"), do: "work was DISPATCHED to it and ran as a generic agent"
  defp source_gloss("request"), do: "an actor asked for it explicitly"
  defp source_gloss("specialist_gap"), do: "the orchestrator found no specialist"
  defp source_gloss("board_class"), do: "a class of board items nobody decides"

  defp source_gloss(_), do: "another seam"

  defp pre_line(%{rung: rung, detail: detail}),
    do: "#{rung} — #{String.slice(to_string(detail), 0, 300)}"

  defp pre_line(_), do: "(not run)"

  defp enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  @doc false
  def follow(key, job_id, opts \\ []) do
    job_fn = Keyword.get(opts, :job_fn, &SpawnProposal.builder_outcome/1)
    deadline = System.monotonic_time(:millisecond) + @job_timeout_s * 1000

    Stream.repeatedly(fn ->
      cond do
        job_fn.(job_id) != :running -> :ended
        System.monotonic_time(:millisecond) > deadline -> :timeout
        true -> Process.sleep(Keyword.get(opts, :follow_interval_ms, 5_000)) && nil
      end
    end)
    |> Enum.find(&(&1 != nil))

    conclude(key, opts)
  rescue
    _ -> :ok
  end

  @spec conclude(String.t(), keyword()) :: map() | :running | :none
  def conclude(key, opts \\ []) do
    ensure_memo()
    job_fn = Keyword.get(opts, :job_fn, &SpawnProposal.builder_outcome/1)
    text_fn = Keyword.get(opts, :text_fn, &result_text/1)

    case :ets.lookup(@memo, {:job, key}) do
      [{_, %{job: job_id, since: since} = st}] ->
        expired = DateTime.diff(DateTime.utc_now(), since) > @job_timeout_s

        if job_fn.(job_id) != :running or expired do
          if :ets.take(@memo, {:job, key}) != [] do
            text = text_fn.(job_id)

            case halted_without_verdict(job_id, text, opts) do
              nil -> conclude_verdict(key, job_id, st, text, opts)
              halt -> conclude_halted(key, job_id, st, halt)
            end
          else
            :none
          end
        else
          :running
        end

      _ ->
        :none
    end
  rescue
    e ->
      Logger.warning("[gap-triage] conclude #{key} failed: #{Exception.message(e)}")
      :none
  end

  defp halted_without_verdict(job_id, text, opts) do
    if is_binary(text) and String.trim(text) != "",
      do: nil,
      else: Keyword.get(opts, :halt_fn, &Crane.Jobs.Ending.halt_of/1).(job_id)
  end

  defp conclude_halted(key, job_id, st, halt) do
    failures = halts_in_a_row(key) + 1
    until = DateTime.add(DateTime.utc_now(), halt_wait_s(failures), :second)
    :ets.delete(@memo, {:triaged, key})
    :ets.insert(@memo, {{:halted, key}, %{until: until, failures: failures, job: job_id}})

    out = %{
      key: key,
      need: st.record[:need],
      job_id: job_id,
      halt: to_string(halt.halt),
      step: halt.step,
      ran: halt.ran,
      halts_in_a_row: failures,
      retry_after: DateTime.to_iso8601(until),
      why:
        "the triage job ended on an infrastructure halt (#{Crane.Jobs.Ending.describe(halt)}) and left no verdict: not triaged, the need and its trace stand as they were"
    }

    emit("gap_triage_halted", out)

    Logger.info(
      "[gap-triage] #{key}: triage job #{job_id} halted on infrastructure (#{Crane.Jobs.Ending.describe(halt)}) — no verdict, retry after #{out.retry_after}"
    )

    Map.put(out, :halted, true)
  end

  @halt_wait_base_s 50 * 60
  @halt_wait_max_s 24 * 3600

  @spec halt_wait_s(pos_integer()) :: pos_integer()
  def halt_wait_s(n) when is_integer(n) and n >= 1,
    do: min(@halt_wait_base_s * Integer.pow(2, min(n - 1, 8)), @halt_wait_max_s)

  @spec halted_until(String.t(), DateTime.t()) :: DateTime.t() | nil
  def halted_until(key, now \\ DateTime.utc_now()) do
    ensure_memo()

    case :ets.lookup(@memo, {:halted, key}) do
      [{_, %{until: %DateTime{} = until}}] ->
        if DateTime.compare(until, now) == :gt, do: until, else: nil

      _ ->
        nil
    end
  end

  defp halts_in_a_row(key) do
    case :ets.lookup(@memo, {:halted, key}) do
      [{_, %{failures: n}}] when is_integer(n) -> n
      _ -> 0
    end
  end

  defp conclude_verdict(key, job_id, st, text, opts) do
    :ets.delete(@memo, {:halted, key})

    verdict =
      read_verdict(text, Map.merge(st.record, %{key: key, job_id: job_id, pre: st.pre}), opts)

    emit("gap_triaged", Map.drop(verdict, [:draft_raw]))

    if verdict.remedy == "unreadable" and memo_once({:retry, key}, {:rerun_of, job_id}),
      do: :ets.delete(@memo, {:triaged, key})

    routed = route(verdict, opts)
    Map.put(verdict, :routed, routed)
  end

  @doc false
  def result_text(job_id) do
    job_id
    |> ContextBuffer.get()
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{role: "observation", meta: %{tool_name: "done"}, content: %{ok: true, value: v}}
      when is_map(v) ->
        Map.get(v, "result") || Map.get(v, :result)

      _ ->
        nil
    end)
    |> case do
      r when is_binary(r) -> Crane.SourceClaims.strip(r)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @spec read_verdict(String.t() | nil, map(), keyword()) :: map()
  def read_verdict(text, record, opts \\ []) do
    resolves_fn = Keyword.get(opts, :resolves_fn, &resolves?/1)
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)
    exists_fn = Keyword.get(opts, :exists_fn, fn id -> soul_fn.(id) != nil end)

    base = %{
      key: record[:key],
      need: record[:need],
      job_id: record[:job_id],
      pre_check: record[:pre],
      sources: record[:sources],
      first_seen: record[:first_seen],
      last_seen: record[:last_seen],
      source_jobs:
        Enum.uniq(List.wrap(record[:job_ids]) ++ List.wrap(record[:all_job_ids]))
        |> Enum.filter(&is_binary/1)
    }

    case extract(text) do
      {:ok, v} ->
        remedy = v |> Map.get("remedy") |> to_string() |> String.trim() |> String.downcase()
        record_jobs = MapSet.new(List.wrap(record[:job_ids]) ++ List.wrap(record[:all_job_ids]))

        evidence =
          v |> Map.get("evidence") |> List.wrap() |> Enum.filter(&is_map/1) |> Enum.take(6)

        cited =
          evidence
          |> Enum.map(&to_string(&1["job"]))
          |> Enum.filter(&MapSet.member?(record_jobs, &1))

        holder = v |> Map.get("holder") |> blank()
        missing = v |> Map.get("missing") |> blank()
        draft = if is_map(v["draft"]), do: v["draft"], else: nil

        {final, reclassified, problems} =
          cond do
            remedy not in @remedies ->
              {"unreadable", nil,
               ["remedy '#{remedy}' is not one of #{Enum.join(@remedies, ", ")}"]}

            remedy in ["role_gap", "tool_gap"] and
                existence_rung(record[:pre]) != nil ->
              {"naming", remedy,
               [
                 "pre-check #{existence_rung(record[:pre])}: " <>
                   to_string(pre_detail(record[:pre]))
               ]}

            remedy == "role_gap" ->
              case role_gap_problems(draft, missing, resolves_fn, exists_fn) do
                {[], []} ->
                  {"role_gap", nil, []}

                {tool_problems, other} when tool_problems != [] ->
                  {"tool_gap", "role_gap", tool_problems ++ other}

                {[], other} ->
                  {"role_gap", nil, other}
              end

            remedy == "tool_gap" and is_binary(missing) and resolves_fn.(normalize_id(missing)) ->
              {"naming", remedy,
               [
                 "'#{missing}' exists today (a registered tool or actor) — naming, not a gap"
               ]}

            remedy == "staffing" ->
              soul = holder && soul_fn.(holder)

              cond do
                is_nil(holder) ->
                  {"staffing", nil, ["staffing names no holder"]}

                is_nil(soul) ->
                  {"staffing", nil, ["staffing holder '#{holder}' is not an actor"]}

                soul[:status] in ["active", "idle"] ->
                  {"naming", "staffing",
                   ["'#{holder}' is routable already — a naming problem, not staffing"]}

                true ->
                  {"staffing", nil, []}
              end

            remedy == "naming" and is_binary(holder) and not resolves_fn.(holder) and
                holder_ids(holder, opts).specific == [] ->
              {"naming", nil, ["naming holder '#{holder}' resolves to no tool or actor"]}

            true ->
              {remedy, nil, []}
          end

        holder =
          if final == "naming" and reclassified == "tool_gap",
            do: holder || missing,
            else: holder

        sources = record[:sources] || %{}
        claimed_finding = normalize_finding(v["finding"])

        checked = %{
          remedy: final,
          parsed: true,
          grounded: cited != [],
          holder: holder,
          missing: missing,
          need: record[:need]
        }

        builds_ctx = %{
          builds: List.wrap(record[:builds]),
          need: record[:need],
          spellings: List.wrap(record[:spellings])
        }

        {finding, finding_by, finding_basis} =
          finding(checked, record[:pre], claimed_finding, builds_ctx)

        problems =
          if is_binary(claimed_finding) and claimed_finding != finding and
               finding_by == "runtime",
             do:
               problems ++
                 [
                   "finding: the agent said #{claimed_finding}; the runtime holds #{finding} (#{finding_basis})"
                 ],
             else: problems

        claimed_current = normalize_current(v["current"])

        current =
          current_state(
            record,
            record[:pre],
            if(final == "naming",
              do: Keyword.put(opts, :holder, holder),
              else: [events_fn: fn _ -> [] end]
            )
          )

        problems =
          if is_binary(claimed_current) and claimed_current == "works_now" and
               not current.works_now,
             do:
               problems ++
                 [
                   "current: the agent says it works now; the runtime's pre-check (#{current.rung}) does not show it"
                 ],
             else: problems

        problems =
          if current.served_at_ask and claimed_finding in ["not_checked", "not_found"],
            do:
              problems ++
                [
                  "finding: the agent said #{claimed_finding}; the runtime holds served at the ask (#{served_note(current)})"
                ],
            else: problems

        Map.merge(base, %{
          current_state: current,
          fixed_since: current.fixed_since,
          served_at_ask: current.served_at_ask,
          claimed_current: claimed_current,
          finding: finding,
          claimed_finding: claimed_finding,
          finding_by: finding_by,
          finding_basis: finding_basis,
          remedy: final,
          claimed_remedy: remedy,
          reclassified_from: reclassified,
          confidence: v |> Map.get("confidence") |> blank() || "unstated",
          reason: v |> Map.get("reason") |> blank() |> then(&(&1 && String.slice(&1, 0, 600))),
          evidence:
            Enum.map(
              evidence,
              &%{
                job: to_string(&1["job"]),
                read: &1["read"] |> to_string() |> String.slice(0, 300)
              }
            ),
          cited_record_jobs: cited,
          grounded: cited != [],
          holder: holder,
          missing: missing,
          draft:
            draft &&
              Map.take(draft, ~w(actor_id purpose role steps acceptance_goal acceptance_expect)),
          problems: problems,
          demand: Enum.any?(Map.keys(sources), &(&1 != "find_capability")),
          parsed: true
        })

      {:error, why} ->
        Map.merge(base, %{
          remedy: "unreadable",
          claimed_remedy: nil,
          reclassified_from: nil,
          confidence: nil,
          reason: nil,
          evidence: [],
          cited_record_jobs: [],
          grounded: false,
          holder: nil,
          missing: nil,
          draft: nil,
          problems: [why],
          parsed: false,
          finding: "undetermined",
          claimed_finding: nil,
          finding_by: "runtime",
          finding_basis: "no readable verdict"
        })
    end
  rescue
    e ->
      %{
        key: record[:key],
        need: record[:need],
        job_id: record[:job_id],
        remedy: "unreadable",
        parsed: false,
        grounded: false,
        finding: "undetermined",
        problems: ["the verdict could not be read: " <> Exception.message(e)]
      }
  end

  defp existence_rung(%{rung: r})
       when r in [:parameter_value, :covered, :is_a_tool, :holders_exist],
       do: r

  defp existence_rung(%{rung: r})
       when r in ["parameter_value", "covered", "is_a_tool", "holders_exist"],
       do: r

  defp existence_rung(_), do: nil

  defp pre_detail(%{detail: d}), do: d
  defp pre_detail(_), do: nil

  @spec finding(map(), map() | nil, String.t() | nil, map()) ::
          {String.t(), String.t(), String.t()}
  def finding(verdict, pre, claimed \\ nil, builds_ctx \\ %{}) do
    remedy = verdict[:remedy]
    rung = pre && to_string(pre[:rung] || pre["rung"])
    gap? = remedy in ["tool_gap", "role_gap"]

    built_by_need =
      if gap?,
        do: built_match(builds_ctx, [builds_ctx[:need] | List.wrap(builds_ctx[:spellings])], :id)

    built_by_agent =
      if gap? and claimed == "not_found",
        do: built_match(builds_ctx, [verdict[:holder], verdict[:missing]], :path)

    cond do
      verdict[:parsed] != true or remedy in [nil, "unreadable"] ->
        {"undetermined", "runtime", "no readable verdict"}

      remedy == "noise" ->
        {"not_a_need", "runtime", "the verdict says noise"}

      verdict[:grounded] != true ->
        {"undetermined", "runtime", "the verdict cites no job of its record"}

      gap? and built_by_need != nil ->
        {"not_found", "runtime",
         "built since the asks: #{built_by_need.path || built_by_need.name} (#{built_by_need.kind}, in no directory) — publish or register it, do not build it again"}

      gap? and built_by_agent != nil ->
        {"not_found", "agent",
         "built since the asks: #{built_by_agent.path || built_by_agent.name} (#{built_by_agent.kind}, in no directory) — the agent read the build list"}

      remedy in ["tool_gap", "role_gap"] ->
        {"absent", "runtime", "#{remedy}: nothing under any name does it — create it or escalate"}

      remedy == "staffing" ->
        {"not_found", "runtime",
         "#{verdict[:holder] || "a holder"} exists but is not admitted — admit or staff it"}

      remedy == "naming" and claimed in ["not_checked", "not_found"] ->
        {claimed, "agent",
         "naming: exists as #{verdict[:holder] || "an existing id"}; the agent read the source jobs"}

      remedy == "naming" and
          (rung == "is_a_tool" or (rung == "holders_exist" and routable_detail?(pre))) ->
        {"not_checked", "runtime",
         "pre-check #{rung}: reachable under this name — the check that missed it is what to fix"}

      remedy == "naming" ->
        {"undetermined", "runtime",
         "naming, and nothing says whether the asker could reach #{verdict[:holder] || "it"} then"}

      true ->
        {"undetermined", "runtime", "remedy #{remedy}"}
    end
  end

  defp routable_detail?(pre),
    do: pre |> pre_detail() |> to_string() |> String.contains?("routable already")

  @spec recent_builds(map(), keyword()) :: [map()]
  def recent_builds(record, opts \\ []) do
    since = since_of(record)
    drafts_fn = Keyword.get(opts, :drafts_fn, &drafts_since/1)
    publishes_fn = Keyword.get(opts, :publishes_fn, &publishes_since/1)

    (safe_builds(drafts_fn, since, "drafts") ++ safe_builds(publishes_fn, since, "publishes"))
    |> Enum.sort_by(&to_string(&1[:at] || ""), :desc)
    |> Enum.take(@max_builds + 1)
  end

  defp safe_builds(fun, since, what) do
    fun.(since) |> List.wrap() |> Enum.filter(&is_map/1)
  rescue
    e ->
      Crane.FailSoft.record("triage.recent_builds.#{what}", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("triage.recent_builds.#{what}", {:exit, reason})
      []
  end

  @doc false
  def since_of(record) do
    fallback = DateTime.add(DateTime.utc_now(), -7 * 86_400, :second)

    case record[:first_seen] do
      %DateTime{} = dt ->
        DateTime.add(dt, -3_600, :second)

      s when is_binary(s) ->
        case DateTime.from_iso8601(s) do
          {:ok, dt, _} -> DateTime.add(dt, -3_600, :second)
          _ -> fallback
        end

      _ ->
        fallback
    end
  end

  defp drafts_since(since) do
    root = Path.dirname(Crane.Scripts.drafts_dir("owner"))
    since_posix = DateTime.to_unix(since)

    case File.ls(root) do
      {:ok, owners} ->
        for owner <- Enum.sort(owners),
            dir = Path.join(root, owner),
            File.dir?(dir),
            {:ok, files} <- [File.ls(dir)],
            file <- Enum.sort(files),
            path = Path.join(dir, file),
            {:ok, %File.Stat{type: :regular, mtime: mtime}} <- [File.stat(path, time: :posix)],
            mtime >= since_posix do
          %{
            kind: "draft",
            owner: owner,
            name: Path.rootname(file),
            path: path,
            at: mtime |> DateTime.from_unix!() |> DateTime.to_iso8601()
          }
        end

      _ ->
        []
    end
  end

  defp publishes_since(since) do
    "improvement:tool_usage"
    |> EventLog.recent(@usage_scan)
    |> Enum.filter(fn e ->
      e[:type] == "tool_dispatched" and payload_of(e)["tool_name"] == "script_publish" and
        at_after?(e[:at], since)
    end)
    |> Enum.map(&payload_of(&1)["job_id"])
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.take(8)
    |> Enum.flat_map(fn job ->
      "job:#{job}"
      |> EventLog.recent(300)
      |> Enum.filter(fn e ->
        e[:type] == "tool_call" and payload_of(e)["tool"] == "script_publish"
      end)
      |> Enum.map(fn e ->
        params = payload_of(e)["params"] || %{}

        %{
          kind: "publish_attempt",
          job: job,
          name: params["name"],
          path: params["path"],
          at: at_iso(e[:at])
        }
      end)
    end)
  end

  defp payload_of(e), do: Crane.JsonSafe.sanitize(e[:payload] || e["payload"] || %{})

  defp at_after?(%DateTime{} = at, since), do: DateTime.compare(at, since) != :lt

  defp at_after?(%NaiveDateTime{} = at, since),
    do: at_after?(DateTime.from_naive!(at, "Etc/UTC"), since)

  defp at_after?(at, since) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> at_after?(dt, since)
      _ -> false
    end
  end

  defp at_after?(_, _), do: false

  defp at_iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp at_iso(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at)
  defp at_iso(at) when is_binary(at), do: at
  defp at_iso(_), do: nil

  @doc false
  def render_builds(builds) do
    builds = builds |> List.wrap() |> Enum.filter(&is_map/1)

    case builds do
      [] ->
        "  (none)"

      _ ->
        shown = Enum.take(builds, @max_builds)

        lines =
          Enum.map(shown, fn b ->
            who = b[:owner] || b[:job] || "?"
            "  - #{b[:kind]} #{b[:name] || "?"} #{b[:path] || ""} by #{who} (#{b[:at] || "?"})"
          end)

        more =
          if length(builds) > @max_builds,
            do: ["  - … the list was cut at #{@max_builds} entries (newest first)"],
            else: []

        Enum.join(lines ++ more, "\n")
    end
  end

  defp built_match(%{builds: builds}, names, how) when is_list(builds) and builds != [] do
    names =
      names
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.reject(&(&1 == ""))

    Enum.find(builds, fn b ->
      bname = id_key(to_string(b[:name] || ""))
      bpath = String.downcase(to_string(b[:path] || ""))
      base = bpath |> Path.basename() |> Path.rootname()

      Enum.any?(names, fn n ->
        case how do
          :id ->
            bname != "" and id_key(n) == bname

          :path ->
            (bpath != "" and (n == bpath or String.contains?(n, bpath))) or
              (base != "" and String.length(base) >= 3 and String.contains?(n, base))
        end
      end)
    end)
  end

  defp built_match(_, _, _), do: nil
  defp id_key(s), do: s |> normalize_id() |> String.replace(~r/[_\s]+/, "-")

  @spec current_state(map(), map() | nil, keyword()) :: map()
  def current_state(record, pre, opts \\ []) do
    rung = pre && (pre[:rung] || pre["rung"])

    works_now =
      existence_rung(pre) != nil and (to_string(rung) != "holders_exist" or routable_detail?(pre))

    holder = holder_ids(Keyword.get(opts, :holder), opts)
    jobs = if works_now or holder.specific != [], do: source_events(record, opts), else: []

    names =
      [record[:need] | List.wrap(record[:spellings])]
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.uniq()

    failed_then =
      if works_now,
        do:
          jobs
          |> Enum.flat_map(fn {job, events} ->
            events |> refused_calls(names) |> Enum.map(&Map.put(&1, :job, job))
          end)
          |> Enum.take(3),
        else: []

    served_then =
      jobs
      |> Enum.flat_map(fn {job, events} ->
        served_calls(events, names, holder) |> Enum.map(&Map.put(&1, :job, job))
      end)
      |> Enum.take(3)

    %{
      works_now: works_now,
      rung: rung && to_string(rung),
      detail: pre && pre_detail(pre) && String.slice(to_string(pre_detail(pre)), 0, 300),
      failed_then: failed_then,
      fixed_since: works_now and failed_then != [],
      served_then: served_then,
      served_at_ask: served_then != [],
      by: "runtime"
    }
  end

  defp source_events(record, opts) do
    events_fn = Keyword.get(opts, :events_fn, &stored_events/1)

    record
    |> Map.get(:job_ids, [])
    |> List.wrap()
    |> Enum.take(@current_jobs)
    |> Enum.reduce_while([], fn job, acc ->
      case events_fn.(job) do
        :unreadable -> {:halt, acc}
        events when is_list(events) -> {:cont, [{job, events} | acc]}
        _ -> {:cont, acc}
      end
    end)
    |> Enum.reverse()
  rescue
    e ->
      Crane.FailSoft.record("triage.source_events", e)
      []
  end

  defp stored_events(job) do
    case EventLog.fetch("job:" <> job, @current_events) do
      {:ok, events, _meta} ->
        events

      {:error, reason} ->
        Crane.FailSoft.record("triage.stored_events", reason)
        :unreadable
    end
  end

  defp holder_ids(holder, opts) when is_binary(holder) do
    resolves_fn = Keyword.get(opts, :resolves_fn, &resolves?/1)

    tokens =
      ~r/[A-Za-z0-9][A-Za-z0-9_-]{2,}/
      |> Regex.scan(holder)
      |> Enum.map(&hd/1)
      |> Enum.map(&String.downcase/1)
      |> Enum.uniq()

    callables =
      tokens
      |> Enum.filter(&resolves_fn.(&1))
      |> Enum.map(&fold_id/1)
      |> Enum.uniq()

    unknown =
      tokens
      |> Enum.filter(&(String.contains?(&1, ["_", "-"]) or String.match?(&1, ~r/\d/)))
      |> Enum.reject(&(fold_id(&1) in callables))

    open_tool_fn = Keyword.get(opts, :open_tool_fn, &open_tool?/1)

    if unknown == [],
      do: %{
        specific: callables,
        callables: callables,
        open_tool_fn: open_tool_fn
      },
      else: %{specific: [], callables: []}
  rescue
    e ->
      Crane.FailSoft.record("triage.holder_ids", e)
      %{specific: [], callables: []}
  end

  defp holder_ids(_, _), do: %{specific: [], callables: []}

  defp fold_id(s), do: s |> to_string() |> String.downcase() |> String.replace("-", "_")
  defp served_calls(_events, _names, %{specific: []}), do: []

  defp served_calls(events, names, holder) do
    case served_by_lookup(events, names, holder) do
      [] -> served_by_generic_route(events, names, holder)
      found -> found
    end
  end

  defp served_by_generic_route(
         events,
         names,
         %{callables: [_ | _] = tools, open_tool_fn: open_tool_fn} = holder
       ) do
    if Enum.all?(tools, open_tool_fn) do
      events
      |> Enum.sort_by(&event_order/1)
      |> Enum.flat_map(fn e ->
        p = event_payload(e)
        route = field(p, :route_info) || %{}
        asked = to_string(field(route, :capability) || "")

        if event_type(e) == "delegation" and to_string(field(route, :via)) == "not_found" and
             String.downcase(asked) in names and
             to_string(field(p, :outcome)) == "success",
           do: [
             %{
               shown_by: "delegate",
               asked: asked,
               used: "a generic agent",
               holder: Enum.join(holder.specific, ", ")
             }
           ],
           else: []
      end)
      |> Enum.take(1)
    else
      []
    end
  end

  defp served_by_generic_route(_events, _names, _holder), do: []

  defp open_tool?(id) do
    tools = EDS.list_tools() |> Enum.map(&fold_id/1)
    name = Enum.find(Crane.Tool.ActorGate.gated_tools(), id, &(fold_id(&1) == id))
    id in tools and Crane.Tool.ActorGate.refusal(name, nil) == nil
  rescue
    e ->
      Crane.FailSoft.record("triage.open_tool", e)
      false
  catch
    :exit, reason ->
      Crane.FailSoft.record("triage.open_tool", {:exit, reason})
      false
  end

  defp served_by_lookup(events, names, holder) do
    pairs = paired_calls(events)

    pairs
    |> Enum.with_index()
    |> Enum.flat_map(fn {{tool, params, result}, i} ->
      asked =
        is_map(params) &&
          to_string(Map.get(params, "capability", Map.get(params, :capability, "")))

      with true <-
             tool == "find_capability" and is_binary(asked) and String.downcase(asked) in names,
           true <- field(result, :ok) == true,
           text = fold_id(lookup_text(field(result, :value))),
           true <- Enum.all?(holder.specific, &String.contains?(text, &1)),
           {used_tool, _, _} <-
             Enum.find(Enum.drop(pairs, i + 1), fn {t, p, r} ->
               field(r, :ok) == true and calls_holder?(t, p, holder)
             end) do
        [
          %{
            shown_by: "find_capability",
            asked: asked,
            used: used_tool,
            holder: Enum.join(holder.specific, ", ")
          }
        ]
      else
        _ -> []
      end
    end)
    |> Enum.take(1)
  end

  defp calls_holder?(tool, params, holder) when is_map(params) do
    t = fold_id(tool)

    cond do
      t in holder.callables ->
        true

      t == "delegate" ->
        fold_id(Map.get(params, "actor_id", Map.get(params, :actor_id, ""))) in holder.callables

      true ->
        false
    end
  end

  defp calls_holder?(_, _, _), do: false

  defp lookup_text(v) when is_binary(v), do: v
  defp lookup_text(v), do: inspect(v, limit: :infinity, printable_limit: :infinity)

  defp paired_calls(events) do
    events
    |> Enum.sort_by(&event_order/1)
    |> Enum.reduce({%{}, []}, fn e, {open, found} ->
      p = event_payload(e)
      tool = to_string(field(p, :tool))

      case event_type(e) do
        "tool_call" ->
          {Map.put(open, tool, field(p, :params)), found}

        "tool_result" when is_map_key(open, tool) ->
          {Map.delete(open, tool), [{tool, open[tool], p} | found]}

        _ ->
          {open, found}
      end
    end)
    |> elem(1)
    |> Enum.reverse()
  end

  defp served_note(%{
         served_then: [%{shown_by: "delegate", asked: asked, holder: holder, job: job} | _]
       }),
       do:
         "delegate '#{asked}' ran as a generic agent in #{job} and ended success; #{holder} is a tool any agent may call, so the generic route was the right one"

  defp served_note(%{served_then: [%{asked: asked, holder: holder, used: used, job: job} | _]}),
    do:
      "find_capability '#{asked}' showed #{holder} in #{job}, and the job then called #{used} successfully"

  defp served_note(%{current_state: %{} = state}), do: served_note(state)
  defp served_note(_), do: "the lookup showed the holder and the job called it"

  defp refused_calls(events, names) do
    events
    |> Enum.sort_by(&event_order/1)
    |> Enum.reduce({%{}, []}, fn e, {open, found} ->
      p = event_payload(e)
      tool = to_string(field(p, :tool))

      case event_type(e) do
        "tool_call" ->
          {Map.put(open, tool, field(p, :params)), found}

        "tool_result" when is_map_key(open, tool) ->
          {Map.delete(open, tool), found ++ refused(tool, open[tool], p, names)}

        _ ->
          {open, found}
      end
    end)
    |> elem(1)
  end

  defp refused(tool, params, result, names) do
    error = String.downcase(to_string(field(result, :error)))

    if field(result, :ok) == false and is_map(params) do
      params
      |> Enum.filter(fn {_k, v} ->
        is_binary(v) and String.downcase(v) in names and
          String.contains?(error, String.downcase(v))
      end)
      |> Enum.map(fn {k, v} ->
        %{
          tool: tool,
          param: to_string(k),
          value: v,
          error: String.slice(to_string(field(result, :error)), 0, 160)
        }
      end)
    else
      []
    end
  end

  defp event_order(%{id: id}) when is_integer(id), do: id

  defp event_order(e),
    do: to_string(field(e, :at) || field(e, :created_at) || field(e, :inserted_at))

  defp event_type(e), do: to_string(field(e, :type) || field(e, :event_type))
  defp event_payload(e), do: field(e, :payload) || field(e, :data) || %{}
  defp field(m, k) when is_map(m), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp field(_, _), do: nil

  @doc false
  def normalize_current(v) when is_binary(v) do
    w = v |> String.downcase() |> String.replace(~r/[^a-z]+/, "_") |> String.trim("_")

    cond do
      String.starts_with?(w, "works_now") or String.starts_with?(w, "works") ->
        "works_now"

      String.starts_with?(w, "still_missing") or String.starts_with?(w, "missing") ->
        "still_missing"

      true ->
        nil
    end
  end

  def normalize_current(_), do: nil

  @doc false
  def normalize_finding(v) when is_binary(v) do
    w = v |> String.downcase() |> String.replace(~r/[^a-z]+/, "_") |> String.trim("_")

    cond do
      w in @findings -> w
      w in ["a", "a_not_checked"] -> "not_checked"
      w in ["b", "b_not_found"] -> "not_found"
      w in ["c", "c_absent", "doesn_t_exist", "does_not_exist"] -> "absent"
      true -> nil
    end
  end

  def normalize_finding(_), do: nil

  defp role_gap_problems(draft, missing, resolves_fn, exists_fn) do
    steps =
      if is_map(draft),
        do: draft |> Map.get("steps") |> List.wrap() |> Enum.filter(&is_map/1),
        else: []

    tool_problems =
      [
        is_binary(missing) &&
          "the verdict names a missing '#{missing}': a role cannot supply a tool",
        is_map(draft) and steps == [] &&
          "the draft lists no steps, so no existing tool is shown to do the work",
        not is_map(draft) &&
          "a role_gap carries no draft, so no existing tool is shown to do the work"
      ] ++
        Enum.map(steps, fn st ->
          tool = st["tool"] |> blank() |> tool_id()

          cond do
            is_nil(tool) ->
              "step '#{String.slice(to_string(st["do"]), 0, 80)}' names no existing tool"

            not resolves_fn.(normalize_id(tool)) ->
              "step '#{String.slice(to_string(st["do"]), 0, 80)}' names '#{tool}', which no registered tool or actor answers to"

            true ->
              nil
          end
        end)

    id = is_map(draft) && blank(draft["actor_id"])
    expect = is_map(draft) && to_string(draft["acceptance_expect"] || "")

    other =
      if is_map(draft) do
        [
          (not is_binary(id) or not Regex.match?(@id_format, id)) &&
            "draft actor_id #{inspect(id)} is not kebab-case",
          is_binary(id) and exists_fn.(id) && "draft actor_id '#{id}' exists already",
          blank(draft["acceptance_goal"]) == nil && "the draft has no acceptance_goal",
          SpawnProposal.expect_problems(expect) |> List.first()
        ]
      else
        []
      end

    {Enum.filter(tool_problems, &is_binary/1), Enum.filter(other, &is_binary/1)}
  end

  @doc false
  def extract(text) when is_binary(text) do
    case lines_verdict(text) do
      {:ok, v} -> {:ok, v}
      :none -> json_verdict(text)
    end
  end

  def extract(_), do: {:error, "the job left no result text"}

  defp lines_verdict(text) do
    tail =
      case Regex.split(~r/^\s*\**VERDICT\**\s*:?\s*$/m, text) do
        [_ | _] = parts when length(parts) > 1 -> List.last(parts)
        _ -> nil
      end

    fields =
      if is_binary(tail) do
        for line <- String.split(tail, "\n"),
            [_, k, v] <- [Regex.run(~r/^\s*[-*]?\s*([a-z_]+)\s*:\s*(.*?)\s*$/i, line)],
            do: {String.downcase(k), v}
      else
        []
      end

    case Enum.find_value(fields, fn {k, v} -> k == "remedy" and v end) do
      nil ->
        :none

      remedy ->
        one = fn k -> Enum.find_value(fields, fn {fk, v} -> fk == k and v end) end
        all = fn k -> for {^k, v} <- fields, do: v end

        evidence =
          for e <- all.("evidence") do
            case Regex.run(~r/^\s*(\S+)\s*(?:—|–|-{1,2}|:)\s*(.*)$/u, e) do
              [_, job, read] -> %{"job" => String.trim(job, ",;`"), "read" => read}
              _ -> %{"job" => e |> String.split() |> List.first() |> to_string(), "read" => e}
            end
          end

        steps =
          for st <- all.("step") do
            case String.split(st, "=>", parts: 2) do
              [d, t] ->
                %{"do" => String.trim(d), "tool" => t |> String.trim() |> String.trim("`")}

              [d] ->
                %{"do" => String.trim(d), "tool" => nil}
            end
          end

        draft =
          if one.("draft_actor_id") || steps != [] do
            %{
              "actor_id" => one.("draft_actor_id"),
              "purpose" => one.("draft_purpose"),
              "role" => one.("draft_role"),
              "steps" => steps,
              "acceptance_goal" => one.("acceptance_goal"),
              "acceptance_expect" => one.("acceptance_expect")
            }
          end

        {:ok,
         %{
           "remedy" => remedy |> String.trim("`*") |> String.trim(),
           "confidence" => one.("confidence"),
           "reason" => one.("reason"),
           "evidence" => evidence,
           "holder" => one.("holder"),
           "missing" => one.("missing"),
           "draft" => draft,
           "finding" => one.("finding"),
           "current" => one.("current")
         }}
    end
  end

  defp json_verdict(text) do
    tail =
      case String.split(text, "VERDICT") do
        [_ | _] = parts when length(parts) > 1 -> List.last(parts)
        _ -> text
      end

    candidates = objects(tail) ++ objects(text)

    case Enum.find_value(candidates, fn c ->
           case Jason.decode(c) do
             {:ok, %{"remedy" => _} = v} -> v
             _ -> nil
           end
         end) do
      nil -> {:error, "no VERDICT with a remedy in the result"}
      v -> {:ok, v}
    end
  end

  defp objects(text) do
    text
    |> String.graphemes()
    |> Enum.with_index()
    |> Enum.reduce({0, nil, []}, fn
      {"{", i}, {0, nil, acc} -> {1, i, acc}
      {"{", _}, {d, s, acc} when d > 0 -> {d + 1, s, acc}
      {"}", i}, {1, s, acc} when is_integer(s) -> {0, nil, [String.slice(text, s..i) | acc]}
      {"}", _}, {d, s, acc} when d > 1 -> {d - 1, s, acc}
      _, st -> st
    end)
    |> elem(2)
  end

  @spec route(map(), keyword()) :: map()
  def route(verdict, opts \\ []) do
    mode = Keyword.get(opts, :mode, mode())
    remedy = verdict[:remedy]

    route =
      cond do
        verdict[:parsed] != true or remedy == "unreadable" ->
          "none:unreadable"

        verdict[:grounded] != true ->
          "none:ungrounded"

        remedy == "naming" and verdict[:fixed_since] == true ->
          "closed"

        remedy == "naming" and verdict[:served_at_ask] == true ->
          "closed"

        remedy == "naming" and verdict[:finding] in ["not_checked", "not_found"] and
            Keyword.get(opts, :naming_route, naming_route()) == :enact ->
          "board:" <> Crane.Principals.responsible()

        remedy in ["naming", "noise"] ->
          "closed"

        remedy == "tool_gap" ->
          "board:" <> Crane.Principals.responsible()

        remedy == "staffing" ->
          "admission:staff"

        remedy == "role_gap" and creation?() and verdict[:demand] == true ->
          "spawn:triage_mandate"

        remedy == "role_gap" ->
          "board:" <> Crane.Principals.responsible()

        true ->
          "none:unknown"
      end

    {enacted, detail} =
      if mode == :enact and not String.starts_with?(route, "none") do
        perform(route, verdict, opts)
      else
        {false,
         if(mode == :enact, do: "nothing to route", else: "observe: recorded what it would do")}
      end

    if route == "closed" do
      emit("spawn_triage_ack", %{
        key: verdict[:key],
        need: verdict[:need],
        remedy: remedy,
        holder: verdict[:holder],
        job_id: verdict[:job_id]
      })
    end

    out = %{route: route, enacted: enacted, detail: detail, mode: to_string(mode)}

    emit(
      "gap_triage_routed",
      Map.merge(out, %{
        key: verdict[:key],
        need: verdict[:need],
        remedy: remedy,
        job_id: verdict[:job_id],
        finding: verdict[:finding],
        fixed_since: verdict[:fixed_since] == true,
        served_at_ask: verdict[:served_at_ask] == true
      })
    )

    if route == "closed" and enacted, do: notify_gap_closed(verdict, remedy, detail, opts)

    notice =
      Keyword.get(opts, :notice_fn, &Crane.Needs.GapNotice.notice/2).(
        gap_notice(verdict, route, enacted, detail),
        Keyword.get(opts, :notice_opts, [])
      )

    Map.put(out, :notice, notice[:disposition])
  rescue
    e -> %{route: "none:error", enacted: false, detail: Exception.message(e)}
  end

  defp notify_gap_closed(verdict, remedy, detail, opts) do
    key = verdict[:key]

    if is_binary(key) and key != "" do
      Keyword.get(opts, :gap_closed_fn, &Crane.Orchestrator.Engine.gap_closed/2).(key, %{
        how: "closed",
        by: "gap_triage",
        remedy: remedy,
        finding: verdict[:finding],
        detail: detail,
        reason: verdict[:reason],
        need: verdict[:need],
        job_id: verdict[:job_id]
      })
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("triage.notify_gap_closed", e)
      :ok
  catch
    :exit, reason ->
      Crane.FailSoft.record("triage.notify_gap_closed", {:exit, reason})
      :ok
  end

  defp perform("closed", %{fixed_since: true} = v, _opts),
    do: {true, "closed: fixed since — #{fixed_since_note(v)}"}

  defp perform("closed", %{served_at_ask: true} = v, _opts),
    do: {true, "closed: served at the ask — #{served_note(v)}"}

  defp perform("closed", _v, _opts), do: {true, "closed: no action"}

  defp perform("board:" <> addressee, v, opts) do
    board_fn = Keyword.get(opts, :board_fn, &Crane.AddressBoard.create/1)

    source_id =
      "gap-triage:#{v[:key]}:#{v[:remedy]}" <>
        if(v[:remedy] == "naming", do: ":#{v[:finding]}", else: "")

    cond do
      Enum.any?(pending_board(), &(Map.get(&1, "source_id") == source_id)) ->
        {false, "a board item for #{source_id} is already pending"}

      true ->
        case board_fn.(board_item(addressee, v, source_id)) do
          {:ok, item} -> {true, "board item #{item["id"]} for #{addressee}"}
          other -> {false, "board item not created: #{inspect(other, limit: 8)}"}
        end
    end
  end

  defp perform("admission:staff", v, opts) do
    staff_fn = Keyword.get(opts, :staff_fn, &Crane.Governance.Admission.staff/2)
    soul = EDS.get_soul(v[:holder])

    r =
      staff_fn.([%{id: v[:holder], status: (soul && soul[:status]) || "shadow"}],
        capability: v[:need],
        seam: :triage,
        from_actor: actor()
      )

    {r[:disposition] in [:petitioned, :admitted], "staff: #{inspect(r[:disposition])}"}
  end

  defp perform("spawn:triage_mandate", v, opts) do
    create_fn = Keyword.get(opts, :create_fn, &SpawnProposal.propose_from_triage/2)

    case create_fn.(v, opts) do
      {:ok, r} ->
        {true, "creation pipeline #{r[:pipeline]} for '#{r[:actor_id]}' awaits #{r[:arbiter]}"}

      {:error, reason} ->
        {false, "creation not opened: #{inspect(reason, limit: 8)}"}
    end
  end

  defp perform(route, _v, _opts), do: {false, "unknown route #{route}"}

  @doc false
  def gap_notice(verdict, route, enacted, detail) do
    remedy = verdict[:remedy]
    finding = verdict[:finding]

    kind =
      case remedy do
        "tool_gap" -> "tool"
        r when r in ["role_gap", "staffing"] -> "actor"
        "naming" when finding == "not_checked" -> "check"
        "naming" when finding == "not_found" -> holder_kind(verdict[:holder])
        _ -> nil
      end

    addressed =
      case route do
        "board:" <> who when enacted == true -> [who]
        _ -> []
      end

    %{
      kind: kind,
      need: verdict[:need],
      key: verdict[:key],
      finding: finding,
      source: verdict[:sources] |> Kernel.||(%{}) |> Map.keys() |> Enum.join(","),
      detected_by: [actor()],
      notified: addressed,
      disposition:
        "#{route} (#{if enacted, do: "done", else: "not done"}: #{String.slice(to_string(detail), 0, 160)})",
      log_only:
        remedy in ["noise", "unreadable", nil] or finding in ["undetermined", "not_a_need"] or
          verdict[:fixed_since] == true or verdict[:served_at_ask] == true or
          String.starts_with?(route, "none"),
      job_id: verdict[:job_id],
      detail: verdict[:reason]
    }
  end

  defp fixed_since_note(v) do
    state = v[:current_state] || %{}

    case state[:failed_then] do
      [%{tool: tool, param: param, value: value, job: job} | _] ->
        "#{tool} refused #{param}=#{value} in #{job}; pre-check today: #{state[:rung]}"

      _ ->
        "pre-check today: #{state[:rung]}"
    end
  end

  defp holder_kind(holder) when is_binary(holder) do
    cond do
      tool_id(holder) != nil -> "tool"
      EDS.get_soul(holder) != nil -> "actor"
      true -> nil
    end
  rescue
    _ -> nil
  end

  defp holder_kind(_), do: nil

  defp pending_board do
    Crane.AddressBoard.all_pending()
  rescue
    e ->
      Crane.FailSoft.record("triage.pending_board", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("triage.pending_board", {:exit, reason})
      []
  end

  @doc false
  def board_item(addressee, v, source_id) do
    what =
      case {v[:remedy], v[:finding]} do
        {"tool_gap", _} ->
          "needs a TOOL/library crane does not have: #{v[:missing] || "(unnamed)"}"

        {"role_gap", _} ->
          "is a ROLE nobody owns; a draft actor '#{get_in(v, [:draft, "actor_id"])}' is attached"

        {"naming", "not_checked"} ->
          "exists as '#{v[:holder] || "?"}', and the seam that asked did not find it: fix the check"

        {"naming", "not_found"} ->
          "exists as '#{v[:holder] || "?"}' but was not reachable as asked: register, alias or admit it"

        {r, _} ->
          r
      end

    %{
      "title" => "Gap triage: '#{v[:need]}' #{what}" |> String.slice(0, 200),
      "role" => "actor",
      "addressee" => addressee,
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => source_id,
      "context" =>
        "gap-triage (job #{v[:job_id]}) classed the capability gap '#{v[:need]}' (key #{v[:key]}) as #{v[:remedy]}" <>
          if(v[:reclassified_from],
            do:
              " (the agent said #{v[:reclassified_from]}; the runtime reclassified it: #{Enum.join(v[:problems] || [], "; ")})",
            else: ""
          ) <>
          ", confidence #{v[:confidence]}. Reason: #{v[:reason]}. Evidence: " <>
          Enum.map_join(v[:evidence] || [], "; ", &"#{&1.job}: #{&1.read}") <>
          if(v[:draft],
            do: ". Draft: " <> String.slice(Jason.encode!(v[:draft]), 0, 1500),
            else: ""
          ) <>
          if(v[:remedy] == "naming", do: naming_context(v), else: ""),
      "next_step" =>
        case {v[:remedy], v[:finding]} do
          {"role_gap", _} ->
            "Read the draft; if the role is real, write its soul and create it through the push door (POST /actors/<id>/upstream with \"create\": true). Stage 2 (spawn_triage_creation) would open the keyed creation instead."

          {"naming", "not_checked"} ->
            "Fix the check at the seam(s) named (#{seams(v)}) so a lookup of '#{v[:need]}' finds '#{v[:holder] || "the holder"}', or close it as fixed-since if the holder arrived after the asks."

          {"naming", _} ->
            "Register, alias or admit '#{v[:holder] || "the holder"}' so it is reachable where '#{v[:need]}' was asked (#{seams(v)}), or close it as fixed-since if it arrived after the asks."

          _ ->
            "Decide whether the missing tool is worth building (a code change or an image rebuild), or decline with a reason."
        end,
      "tags" => ["crane", "gap-triage", v[:remedy] || "unknown"],
      "job_id" => v[:job_id],
      "origin" => v[:origin] || item_origin(v)
    }
  end

  defp item_origin(v) do
    case List.wrap(v[:source_jobs]) do
      [] -> "external"
      jobs -> record_origin(%{job_id: v[:job_id], job_ids: jobs})
    end
  end

  @doc false
  def record_origin(record, origin_of \\ &Crane.Trace.job_origin/1) do
    jobs =
      ([record[:job_id]] ++ List.wrap(record[:job_ids]) ++ List.wrap(record[:all_job_ids]))
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    case jobs do
      [] -> "external"
      list -> list |> Enum.map(origin_of) |> Crane.Trace.least_trusted()
    end
  rescue
    _ -> "external"
  catch
    :exit, _ -> "external"
  end

  defp naming_context(v) do
    pre = v[:pre_check]

    now =
      if is_map(pre),
        do: "#{pre[:rung]} — #{String.slice(to_string(pre[:detail]), 0, 300)}",
        else: "(not run)"

    ". Finding: #{v[:finding]} (#{v[:finding_by] || "?"}: #{v[:finding_basis] || "?"}). " <>
      "The asks: #{v[:first_seen] || "?"} → #{v[:last_seen] || "?"} via #{seams(v)}. " <>
      "The runtime's pre-check at triage time: #{now}. " <>
      "The agent's reading of today: #{v[:claimed_current] || "not stated"}. If what is named arrived after the asks, this is fixed-since: close it."
  end

  defp seams(v),
    do:
      (v[:sources] || %{})
      |> Map.keys()
      |> Enum.join(", ")
      |> then(&if(&1 == "", do: "unknown seam", else: &1))

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    case Keyword.get(opts, :triage_mode, mode()) do
      :off ->
        %{triage: :off}

      _ ->
        ensure_memo()
        load_triaged(opts)

        concluded =
          for {{:job, key}, _} <- :ets.tab2list(@memo), is_map(conclude(key, opts)), do: key

        running = for {{:job, key}, _} <- :ets.tab2list(@memo), do: key

        launched =
          opts
          |> candidates()
          |> Enum.reject(&(&1.key in running))
          |> Enum.take(@max_per_tick)
          |> Enum.map(&launch(&1, opts))

        if Enum.any?(launched, &match?({:error, {:no_triage_actor, _}}, &1)) and
             memo_once(:unavailable_noted) do
          emit("gap_triage_unavailable", %{
            actor: actor(),
            why:
              "the triage specialist is not on the directory; push priv/actors/#{actor()} to POST /actors/#{actor()}/upstream with \"create\": true"
          })
        end

        %{
          triage_concluded: length(concluded),
          triage_launched: Enum.count(launched, &match?({:ok, _}, &1))
        }
    end
  rescue
    e ->
      Logger.warning("[gap-triage] tick failed: #{Exception.message(e)}")
      %{triage_error: Exception.message(e)}
  end

  @spec note_request(String.t(), map(), String.t(), keyword()) :: {:ok, map()}
  def note_request(need, form, proposed_by, opts \\ []) when is_binary(need) do
    ensure_memo()
    key = GapName.key(need)
    job = Keyword.get(opts, :job_id) || "request:#{proposed_by}:#{System.system_time(:second)}"

    SpawnPolicy.note_gap(need, job, DateTime.utc_now(),
      source: "request",
      conversation: Keyword.get(opts, :conversation),
      scope: "live"
    )

    :ets.insert(@memo, {{:request_form, key}, Map.put(form, "requested_by", proposed_by)})

    emit("spawn_request_routed_to_triage", %{
      need: need,
      key: key,
      proposed_by: proposed_by,
      job_id: Keyword.get(opts, :job_id),
      channel: Keyword.get(opts, :channel),
      form: form
    })

    {:ok, %{routed: "triage", need: need, key: key, proposed_by: proposed_by}}
  end

  defp request_form(key) do
    case :ets.lookup(@memo, {:request_form, key}) do
      [{_, f}] -> f
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @spec ensure_triaged_loaded() :: :ok
  def ensure_triaged_loaded do
    ensure_memo()
    load_triaged([])
  end

  @spec running_keys() :: [String.t()]
  def running_keys do
    ensure_memo()
    for {{:job, key}, _} <- :ets.tab2list(@memo), do: key
  end

  @spec last_triaged(String.t()) :: DateTime.t() | nil
  def last_triaged(key) do
    ensure_memo()

    case :ets.lookup(@memo, {:triaged, key}) do
      [{_, %DateTime{} = at}] -> at
      _ -> nil
    end
  end

  defp load_triaged(opts) do
    if memo_once(:loaded) do
      source = Keyword.get(opts, :source, &EventLog.recent/2)
      events = source.(@stream, 1000)

      halted =
        for %{type: "gap_triage_halted", payload: p} <- events,
            j = p["job_id"] || p[:job_id],
            is_binary(j),
            into: MapSet.new(),
            do: j

      for %{type: "gap_triage_launched", payload: p} <- events,
          key = p["key"] || p[:key],
          is_binary(key),
          not MapSet.member?(halted, to_string(p["job_id"] || p[:job_id])),
          {:ok, at, _} <- [DateTime.from_iso8601(to_string(p["at"] || p[:at]))] do
        case last_triaged(key) do
          %DateTime{} = known ->
            if DateTime.compare(at, known) == :gt, do: :ets.insert(@memo, {{:triaged, key}, at})

          nil ->
            :ets.insert(@memo, {{:triaged, key}, at})
        end
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def ensure_memo do
    if :ets.whereis(@memo) == :undefined, do: :ets.new(@memo, [:named_table, :public, :set])

    :ok
  rescue
    ArgumentError -> :ok
  end

  def reset_memo do
    if :ets.whereis(@memo) != :undefined, do: :ets.delete_all_objects(@memo)
    :ok
  end

  defp memo_once(k, v \\ true), do: :ets.insert_new(@memo, {{:once, k}, v})

  defp rerun_of(key) do
    case :ets.lookup(@memo, {:once, {:retry, key}}) do
      [{_, {:rerun_of, job_id}}] -> job_id
      _ -> nil
    end
  end

  defp resolves?(id) when is_binary(id) do
    t = String.replace(id, "-", "_")
    h = String.replace(id, "_", "-")
    tools = EDS.list_tools() |> Enum.map(&String.downcase/1)
    t in tools or h in tools or id in tools or EDS.get_soul(h) != nil or EDS.get_soul(id) != nil
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp resolves?(_), do: false

  defp tool_id(nil), do: nil

  defp tool_id(t) do
    case Regex.run(~r/[A-Za-z0-9][A-Za-z0-9_-]*/, t) do
      [id] -> id
      _ -> nil
    end
  end

  defp normalize_id(id), do: id |> String.trim() |> String.trim("`'\"") |> String.downcase()

  defp blank(nil), do: nil

  defp blank(v) when is_binary(v),
    do: if(String.trim(v) in ["", "null", "none", "n/a"], do: nil, else: String.trim(v))

  defp blank(v), do: blank(to_string(v))

  defp slim(record),
    do:
      Map.take(record, [
        :need,
        :key,
        :spellings,
        :job_ids,
        :all_job_ids,
        :occasions,
        :jobs,
        :sources,
        :first_seen,
        :last_seen,
        :builds
      ])

  defp slim_pre(%{} = pre),
    do: %{
      verdict: pre[:verdict],
      rung: pre[:rung],
      detail: pre[:detail] && String.slice(to_string(pre[:detail]), 0, 300)
    }

  defp slim_pre(_), do: nil

  defp emit(type, payload) do
    emitter = Application.get_env(:crane, :spawn_proposal_emitter, &EventLog.append/3)

    emitter.(
      @stream,
      type,
      Crane.JsonSafe.sanitize(Map.put(payload, :at, DateTime.to_iso8601(DateTime.utc_now())))
    )
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
