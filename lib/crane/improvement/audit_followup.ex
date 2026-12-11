# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.AuditFollowup do
  @moduledoc """
  Turns open audit recommendation items into follow-up work. It groups recommendations by
  their source report, launches one triage job per group under a configured actor and channel,
  and tracks running and recently halted jobs in an ETS memo. It reads the job's verdict
  lines, checks cited identifiers against job evidence, and routes each item to one of a fixed
  set of outcomes: same_as, done, investigate, build, governance, operator, or unclear. A mode
  setting (off, observe, or enact) controls how results are applied.
  - mode/0: reads the :audit_followup_mode setting
  - candidates/1: lists groups eligible for launch, skipping running or halted ones
  - launch/2: enqueues the triage job and records its state
  - read_verdict/3: parses the job's output into verdict lines
  - route/2: maps a verdict to a route
  """

  require Logger

  alias Crane.{AddressBoard, EventLog}
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.SpawnProposal
  alias Crane.Governance.SpawnProposal.Triage
  alias Crane.Improvement.{CuriosityLoop, CycleGrounding}

  @stream "improvement:audit_followup"
  @curiosity_stream "improvement:curiosity"
  @actor "board-closer"
  @channel "curiosity_loop"
  @routes ~w(same_as done investigate build governance operator unclear)
  @max_steps 14
  @max_per_tick 1
  @window_days 7
  @job_timeout_s 2 * 3600
  @max_attempts 2
  @max_hops 5
  @memo :crane_audit_followup_memo
  @rec_id ~r/^audit-rec-(.+)-(\d+)$/
  @summary_chars 900
  @findings_chars 4_000
  @threads_cap 40
  @thread_chars 170
  @investigation_chars 1_500
  @recurrence_chars 300
  @topic_title_chars 140
  @decision_rec_chars 300
  @decision_chars 2_000
  @evidence_text_chars 160
  @evidence_max_lines 25
  @evidence_budget 2_800
  @max_open_topics 3

  @id_token ~r/(?<![\w\/.-])((?:job|pipe|topic|task|prv|dk|audr)-[A-Za-z0-9_-]*[A-Za-z0-9]|lib\/[\w\/.-]*\w)/

  @spec mode() :: :off | :observe | :enact
  def mode do
    case Application.get_env(:crane, :audit_followup_mode, :observe) do
      m when m in [:off, :observe, :enact] -> m
      "enact" -> :enact
      "off" -> :off
      _ -> :observe
    end
  end

  def actor, do: Application.get_env(:crane, :audit_followup_actor, @actor)

  def channel, do: Application.get_env(:crane, :audit_followup_channel, @channel)

  def max_open_topics,
    do: Application.get_env(:crane, :audit_followup_max_open_topics, @max_open_topics)

  def stream, do: @stream

  def routes, do: @routes

  @spec candidates(keyword()) :: [map()]
  def candidates(opts \\ []) do
    ensure_memo()
    b = board(opts)
    report_fn = Keyword.get(opts, :report_fn, &report/1)
    mode = Keyword.get(opts, :mode, mode())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    open = b.all.() |> Enum.filter(&open_rec?/1)

    groups =
      open
      |> Enum.filter(&(followup(&1) == nil))
      |> Enum.group_by(&elem(parse_id(&1["id"]), 0))
      |> Enum.map(fn {rid, items} -> group(rid, rid, items, report_fn.(rid), nil) end)

    retriage =
      open
      |> Enum.filter(&(followup(&1)["route"] == "investigated"))
      |> Enum.map(fn item ->
        {rid, _} = parse_id(item["id"])

        group(
          "rec:" <> item["id"],
          rid,
          [item],
          report_fn.(rid),
          followup(item)["investigation"] || %{}
        )
      end)

    (groups ++ retriage)
    |> Enum.sort_by(&{&1.order, &1.key})
    |> Enum.reject(&(running?(&1.key) or halted_until(&1.key, now) != nil))
    |> Enum.reject(&(mode != :enact and within_window?(&1.key, now)))
  rescue
    e ->
      Crane.FailSoft.record("audit_followup.candidates", e)
      []
  end

  defp group(key, rid, items, record, investigation) do
    entries =
      items
      |> Enum.map(fn item -> %{n: elem(parse_id(item["id"]), 1), id: item["id"], item: item} end)
      |> Enum.sort_by(& &1.n)

    order =
      case record do
        %{"published_at" => at} when not is_nil(at) -> iso(at)
        _ -> items |> Enum.map(&to_string(&1["created"] || "")) |> Enum.min(fn -> "" end)
      end

    %{
      key: key,
      report: rid,
      record: record,
      items: entries,
      investigation: investigation,
      order: order
    }
  end

  defp report(rid) do
    Crane.Auditor.Reports.get(rid)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def parse_id(id) when is_binary(id) do
    case Regex.run(@rec_id, id) do
      [_, rid, n] -> {rid, String.to_integer(n)}
      _ -> {nil, nil}
    end
  end

  def parse_id(_), do: {nil, nil}

  defp rec?(item), do: is_map(item) and elem(parse_id(item["id"]), 0) != nil
  defp open_rec?(item), do: rec?(item) and not AddressBoard.terminal_status?(item["status"])

  defp followup(%{"followup" => %{} = f}), do: f
  defp followup(_), do: nil

  defp recurrences(item), do: List.wrap(item["recurrences"])

  @spec launch(map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def launch(%{key: key} = group, opts \\ []) do
    ensure_memo()
    soul_fn = Keyword.get(opts, :soul_fn, &EDS.get_soul/1)
    enqueue_fn = Keyword.get(opts, :enqueue_fn, &enqueue/1)
    now = Keyword.get(opts, :now, DateTime.utc_now())

    with :ok <- if(soul_fn.(actor()) == nil, do: {:error, {:no_actor, actor()}}, else: :ok),
         :ok <-
           if(running_keys() != [], do: {:error, {:already_running, running_keys()}}, else: :ok),
         :ok <- if(halted_until(key, now) != nil, do: {:error, :halted_recently}, else: :ok),
         payload = job_payload(group, board(opts).all.(), opts),
         {:ok, job_id} <- enqueue_fn.(payload) do
      slim = slim_group(group)
      :ets.insert(@memo, {{:job, key}, %{job: job_id, since: now, group: slim}})
      :ets.insert(@memo, {{:launched, key}, now})

      emit("followup_launched", %{
        key: key,
        report: group.report,
        job_id: job_id,
        items: slim.items,
        investigation: group.investigation,
        mode: to_string(Keyword.get(opts, :mode, mode()))
      })

      Logger.info(
        "[audit-followup] #{key}: triage job #{job_id} launched (#{length(group.items)} recommendation(s))"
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

  defp slim_group(group) do
    %{
      key: group.key,
      report: group.report,
      investigation: group.investigation,
      items: Enum.map(group.items, &%{"n" => &1.n, "id" => &1.id})
    }
  end

  @spec job_payload(map(), [map()], keyword()) :: map()
  def job_payload(group, all_items, opts \\ []) do
    ch = channel()

    %{
      "goal" => goal(group, all_items, opts),
      "max_steps" => @max_steps,
      "channel" => ch,
      "actor_id" => actor(),
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: ch},
      "routing_profile" => "stronger",
      "audit_followup" =>
        if(group.investigation,
          do: %{"report" => group.report, "item" => hd(group.items).id},
          else: %{"report" => group.report}
        )
    }
  end

  defp enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  @spec goal(map(), [map()], keyword()) :: String.t()
  def goal(group, all_items, _opts \\ []) do
    rid = group.report
    r = group.record || %{}
    gone = group.record == nil

    rec_lines =
      Enum.map_join(group.items, "\n", fn %{n: n, id: id, item: item} ->
        "  #{n}. [#{id}] #{squash((item || %{})["description"])}"
      end)

    {threads, total} = thread_heads(all_items, rid)

    thread_lines =
      case threads do
        [] ->
          "  (none)"

        _ ->
          Enum.map_join(threads, "\n", fn t ->
            "  #{t["id"]} (#{t["created"] || "?"}, re-made #{length(recurrences(t))}×): #{clip(t["description"], @thread_chars)}"
          end)
      end

    header =
      if gone,
        do: "An audit committee published report #{rid} (no longer on record)",
        else:
          "An audit committee published report #{rid} (#{r["verdict"]}, #{r["basis"]}, #{String.slice(iso(r["published_at"]), 0, 10)})"

    summary =
      if gone, do: "(report no longer on record)", else: clip(r["summary"] || "", @summary_chars)

    investigated =
      case group.investigation do
        %{} = inv ->
          "\n\nThis recommendation was investigated:\n" <>
            "  topic: #{inv["topic_id"] || "?"}, status: #{inv["status"] || "?"}, last outcome: #{inv["outcome"] || "?"}, investigating job: #{inv["job"] || "?"}\n" <>
            "  the investigating job's result: " <>
            case inv["result"] do
              t when is_binary(t) and t != "" -> clip_block(t, @investigation_chars)
              _ -> "(its result text is no longer held)"
            end <>
            "\nRead it before you decide. A second \"investigate\" for this recommendation is not accepted: decide what the investigation's answer means (done — cite its topic or job id —, build, governance, operator, unclear)."

        _ ->
          ""
      end

    """
    AUDIT FOLLOW-UP TRIAGE. #{header}. Its recommendations are on the board as items audit-rec-#{rid}-<n>, and nothing has acted on them yet. For each one, decide where it should GO. You decide nothing else: nothing you write closes, grants, rejects or changes anything. The runtime routes your verdict, and an investigation, a builder, the system's governance or the operator acts on it.

    The report's summary: #{summary}

    The report's findings:
    #{findings_block(r)}

    The recommendations still open (each is a board item; E-numbers are the report's evidence ids):
    #{rec_lines}

    Recommendations ALREADY ON FILE from earlier reports and still open (most re-made first, then newest; #{length(threads)} shown of #{total}):
    #{thread_lines}#{investigated}

    The routes — exactly one per recommendation:
      same_as <item id> — it asks for the same thing as a recommendation already on file above, or as an EARLIER-numbered one in this report (three seats write a report and often repeat each other). Same thing means: one piece of work would satisfy both. Name that item. A recommendation on the same subject that asks for something DIFFERENT is not same_as.
      done — what it asks for already exists, was already decided, or its condition is gone. Only when you READ the record that shows it, in this job: name the tool and the id you read. A recommendation you merely think is unnecessary is not done; rejecting a recommendation is not yours.
      investigate — it asks a QUESTION that reading can answer: the event store (event_stats), a job (job_record), the code or its docs (source_read). Crane's own investigation takes it. Write the question so that someone holding only those tools could answer it.
      build — it needs a change to code, configuration, a soul or the image. A running crane cannot make that change; it goes to the build queue. Say what would change and where, as far as you can tell.
      governance — it changes what an actor MAY do: a grant or its terms, a threshold, a guard's mode, who holds a privilege. That is a vote or the operator's decision, never something a builder just does. Say what would be decided.
      operator — only the operator can answer it: the operator's own past act or preference, or a provenance only the operator knows.
      unclear — you cannot tell. Say what is missing.
    Between build and governance: a change to who may act, or how much (a limit, a mode, a grant), is governance even though code implements it. When a recommendation both asks a question and proposes a change, the question comes first: investigate. A recommendation worded as 'if', 'whether', 'consider', 'confirm', 'review why' is a question first: investigate.

    Method (#{@max_steps} steps, READ ONLY — do not delegate, decide, file, notify or send anything):
    1. Everything about the report is above; you cannot read more of it from this channel.
    2. Where a recommendation rests on a fact you can check with ONE read (a job with job_record, a count with event_stats, the code with source_read), check it — that often settles done against investigate. Do not run the investigation itself here.
    3. Compare each recommendation with the list on file and with the earlier ones in this report.
    Then call done with status "success" and put the verdict IN the result parameter, as plain lines — the word VERDICT on its own line, then one line per recommendation, in order, no JSON:
    VERDICT
    <n>: <route> | <the item id for same_as; the tool and record id you read for done; otherwise -> | <one sentence: for investigate the question; for build what and where; for governance what is to be decided; otherwise why>
    """
    |> String.trim()
  end

  defp findings_block(r) do
    lines =
      r
      |> Map.get("findings")
      |> List.wrap()
      |> Enum.map(fn
        %{} = f ->
          ev = f["evidence"] || f[:evidence]
          ids = if is_list(ev), do: Enum.join(ev, ","), else: to_string(ev || "?")
          "  #{ids}: #{squash(f["finding"] || f[:finding] || f["text"] || inspect(f))}"

        s when is_binary(s) ->
          "  " <> squash(s)

        other ->
          "  " <> inspect(other, limit: 20)
      end)

    case lines do
      [] -> "  (none on record)"
      _ -> lines |> Enum.join("\n") |> clip_block(@findings_chars)
    end
  end

  @spec thread_heads([map()], String.t() | nil) :: {[map()], non_neg_integer()}
  def thread_heads(all_items, rid) do
    heads =
      all_items
      |> Enum.filter(&(open_rec?(&1) and elem(parse_id(&1["id"]), 0) != rid))
      |> sort_heads()

    {Enum.take(heads, @threads_cap), length(heads)}
  end

  defp sort_heads(items) do
    Enum.sort_by(items, fn i ->
      {rid, n} = parse_id(i["id"])

      {-length(recurrences(i)), invert(to_string(i["created"] || "")), invert(to_string(rid)),
       -(n || 0)}
    end)
  end

  defp invert(s), do: s |> :binary.bin_to_list() |> Enum.map(&(255 - &1)) |> Kernel.++([255])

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
    text_fn = Keyword.get(opts, :text_fn, &Triage.result_text/1)

    case :ets.lookup(@memo, {:job, key}) do
      [{_, %{job: job_id, since: since} = st}] ->
        expired = DateTime.diff(DateTime.utc_now(), since) > @job_timeout_s

        if job_fn.(job_id) != :running or expired do
          if :ets.take(@memo, {:job, key}) != [] do
            text = text_fn.(job_id)
            group = regroup(st.group, opts)

            cond do
              blank?(text) ->
                case Keyword.get(opts, :halt_fn, &Crane.Jobs.Ending.halt_of/1).(job_id) do
                  nil ->
                    no_verdict(
                      group,
                      job_id,
                      "followup_unreadable",
                      "the job left no result text",
                      nil,
                      opts
                    )

                  halt ->
                    no_verdict(
                      group,
                      job_id,
                      "followup_halted",
                      "the job ended on an infrastructure halt (#{Crane.Jobs.Ending.describe(halt)}) and left no verdict",
                      halt,
                      opts
                    )
                end

              true ->
                conclude_verdict(group, job_id, text, opts)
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
      Logger.warning("[audit-followup] conclude #{key} failed: #{Exception.message(e)}")
      :none
  end

  defp regroup(slim, opts) do
    b = board(opts)

    items =
      Enum.map(slim.items || [], fn i -> %{n: i["n"], id: i["id"], item: b.get.(i["id"])} end)

    %{
      key: slim.key,
      report: slim.report,
      investigation: slim.investigation,
      items: items,
      record: nil
    }
  end

  defp conclude_verdict(group, job_id, text, opts) do
    verdict = read_verdict(text, group, Keyword.put(opts, :job_id, job_id))

    if verdict.parsed != true do
      no_verdict(
        group,
        job_id,
        "followup_unreadable",
        "no VERDICT line with a readable recommendation line",
        nil,
        opts
      )
    else
      attempts = if verdict.missing == [], do: 0, else: attempts(group.key) + 1
      :ets.delete(@memo, {:halted, group.key})

      :ets.insert(
        @memo,
        {{:attempts, group.key}, %{n: attempts, jobs: attempt_jobs(group.key, attempts, job_id)}}
      )

      emit("followup_verdict", %{
        key: group.key,
        report: group.report,
        job_id: job_id,
        lines: Enum.map(verdict.lines, &line_row/1),
        missing: verdict.missing,
        attempts: attempts,
        mode: to_string(Keyword.get(opts, :mode, mode()))
      })

      routed = route(verdict, opts)

      if verdict.missing != [] and attempts >= @max_attempts,
        do: give_up(group, verdict.missing, opts)

      Map.put(verdict, :routed, routed)
    end
  end

  defp line_row(l) do
    l
    |> Map.take([:n, :item, :route, :claimed, :target, :head, :text, :raw, :problem, :grounded])
    |> Map.reject(fn {_, v} -> is_nil(v) end)
  end

  defp no_verdict(group, job_id, type, why, halt, opts) do
    n = attempts(group.key) + 1
    jobs = attempt_jobs(group.key, n, job_id)
    :ets.insert(@memo, {{:attempts, group.key}, %{n: n, jobs: jobs}})

    retry_after =
      if halt do
        until = DateTime.add(DateTime.utc_now(), Triage.halt_wait_s(n), :second)
        :ets.insert(@memo, {{:halted, group.key}, %{until: until}})
        :ets.delete(@memo, {:launched, group.key})
        DateTime.to_iso8601(until)
      end

    out = %{
      key: group.key,
      report: group.report,
      job_id: job_id,
      attempts: n,
      why: why,
      halt: halt && to_string(halt.halt),
      retry_after: retry_after
    }

    emit(type, out)
    Logger.info("[audit-followup] #{group.key}: job #{job_id} gave no verdict (#{why})")

    if n >= @max_attempts do
      give_up(group, Enum.map(group.items, & &1.n), opts)
    end

    Map.put(out, :no_verdict, true)
  end

  defp give_up(group, ns, opts) do
    {_, jobs} = attempts_full(group.key)
    text = "triage gave no verdict twice (jobs #{Enum.join(Enum.reverse(jobs), ", ")})"
    mode = Keyword.get(opts, :mode, mode())
    b = board(opts)

    for %{n: n, id: id, item: item} <- group.items,
        n in ns,
        item == nil or followup(item) in [nil] or followup(item)["route"] == "investigated" do
      enacted =
        mode == :enact and
          b.annotate.(id, "followup", %{"route" => "unclear", "text" => text, "at" => now_iso()}) ==
            :ok

      emit("followup_routed", %{
        key: group.key,
        report: group.report,
        item: id,
        route: "unclear",
        enacted: enacted,
        detail: text,
        would_route: if(enacted, do: nil, else: "unclear: #{text}")
      })
    end

    :ets.delete(@memo, {:attempts, group.key})
    :ok
  end

  defp attempts(key), do: elem(attempts_full(key), 0)

  defp attempts_full(key) do
    case :ets.lookup(@memo, {:attempts, key}) do
      [{_, %{n: n, jobs: jobs}}] -> {n, jobs}
      _ -> {0, []}
    end
  end

  defp attempt_jobs(_key, 0, _job), do: []

  defp attempt_jobs(key, _n, job),
    do: [job | elem(attempts_full(key), 1)] |> Enum.take(@max_attempts)

  @line ~r/^\s*(\d+)\s*[:.)]\s*(\w+)\b(.*)$/
  @verdict_line ~r/^[\s*#`>_-]*VERDICT\b/
  @rec_token ~r/audit-rec-[a-z0-9-]*[a-z0-9]/

  @spec read_verdict(String.t() | nil, map(), keyword()) :: map()
  def read_verdict(text, group, opts \\ []) do
    job = Keyword.get(opts, :job_id)

    base = %{
      key: group[:key],
      report: group[:report],
      job: job,
      parsed: false,
      lines: [],
      missing: Enum.map(group.items, & &1.n)
    }

    case parse_lines(text) do
      nil ->
        base

      parsed ->
        b = board(opts)

        events =
          Keyword.get_lazy(opts, :events, fn ->
            Keyword.get(opts, :events_fn, &job_events/1).(job)
          end)

        evidence = evidence_texts(events)
        by_n = parsed |> Enum.reverse() |> Map.new(&{&1.n, &1})

        lines =
          for %{n: n} = rec <- group.items, line = by_n[n], line != nil do
            check(line, rec, group, b, evidence, job)
          end

        if lines == [] do
          base
        else
          %{
            base
            | parsed: true,
              lines: lines,
              missing: for(%{n: n} <- group.items, by_n[n] == nil, do: n)
          }
        end
    end
  end

  @spec parse_lines(String.t() | nil) :: [map()] | nil
  def parse_lines(text) when is_binary(text) do
    lines = String.split(text, ~r/\r?\n/)

    case Enum.find_index(lines, &Regex.match?(@verdict_line, &1)) do
      nil ->
        nil

      i ->
        lines
        |> Enum.drop(i + 1)
        |> Enum.flat_map(fn raw ->
          case Regex.run(@line, raw) do
            [_, n, word, rest] ->
              word = String.downcase(word)

              target =
                case Regex.run(@rec_token, rest) do
                  [t] -> t
                  _ -> nil
                end

              text =
                rest
                |> String.split("|")
                |> Enum.map(&String.trim/1)
                |> Enum.reject(&(&1 in ["", "-"] or (word == "same_as" and &1 == target)))
                |> Enum.join(" ")

              [
                %{
                  n: String.to_integer(n),
                  word: word,
                  target: target,
                  text: text,
                  raw: String.trim(raw)
                }
              ]

            _ ->
              []
          end
        end)
    end
  end

  def parse_lines(_), do: nil

  defp check(line, %{n: n, id: id}, group, b, evidence, job) do
    out = %{n: n, item: id, route: line.word, text: line.text, raw: line.raw}

    cond do
      line.word not in @routes ->
        %{out | route: "unclear"}
        |> Map.merge(%{claimed: line.word, problem: "not one of the seven routes"})

      line.word == "investigate" and group[:investigation] != nil ->
        %{out | route: "unclear"}
        |> Map.merge(%{
          claimed: "investigate",
          problem: "investigated already; a second investigate is not accepted"
        })

      line.word == "same_as" ->
        case resolve_head(line.target, id, b.get) do
          {:ok, head} ->
            Map.merge(out, %{target: line.target, head: head})

          {:error, why} ->
            %{out | route: "unclear"}
            |> Map.merge(%{claimed: "same_as", target: line.target, problem: why})
        end

      line.word == "done" ->
        if grounded?(line.text, evidence, group[:investigation], job),
          do: Map.put(out, :grounded, true),
          else:
            %{out | route: "unclear"}
            |> Map.merge(%{
              claimed: "done",
              grounded: false,
              problem: "cites no id this job read with a successful tool call"
            })

      line.text == "" ->
        %{out | route: "unclear"} |> Map.merge(%{claimed: line.word, problem: "no sentence"})

      true ->
        out
    end
  end

  @spec resolve_head(String.t() | nil, String.t(), (String.t() -> map() | nil)) ::
          {:ok, String.t()} | {:error, String.t()}
  def resolve_head(nil, _id, _get), do: {:error, "names no audit-rec item"}
  def resolve_head(id, id, _get), do: {:error, "names itself"}

  def resolve_head(target, id, get) do
    {rid, n} = parse_id(id)
    {trid, tn} = parse_id(target)

    cond do
      trid == nil ->
        {:error, "#{target} is not an audit-rec item"}

      get.(target) == nil ->
        {:error, "#{target} is not on the board"}

      trid == rid and tn >= n ->
        {:error, "#{target} is not an EARLIER recommendation of the same report"}

      true ->
        follow_head(target, id, get, 0)
    end
  end

  defp follow_head(_t, _id, _get, hops) when hops > @max_hops,
    do: {:error, "thread longer than #{@max_hops} hops"}

  defp follow_head(t, id, get, hops) do
    item = get.(t)

    cond do
      item == nil ->
        {:error, "#{t} is not on the board"}

      t == id ->
        {:error, "the thread leads back to this item"}

      not AddressBoard.terminal_status?(item["status"]) ->
        {:ok, t}

      followup(item)["route"] == "same_as" and is_binary(followup(item)["target"]) ->
        follow_head(followup(item)["target"], id, get, hops + 1)

      true ->
        {:error,
         "#{t} is closed (#{item["status"]}): a recommendation re-made after its thread closed is worth a human read"}
    end
  end

  @spec grounded?(String.t(), [String.t()], map() | nil, String.t() | nil) :: boolean()
  def grounded?(text, evidence, investigation \\ nil, own_job \\ nil) do
    hay = evidence |> Enum.join("\n") |> String.downcase()

    inv =
      if is_map(investigation),
        do: Enum.reject([investigation["topic_id"], investigation["job"]], &is_nil/1),
        else: []

    text
    |> id_tokens()
    |> Enum.reject(&(&1 == own_job))
    |> Enum.any?(&(&1 in inv or String.contains?(hay, String.downcase(&1))))
  end

  def id_tokens(text) when is_binary(text),
    do: @id_token |> Regex.scan(text) |> Enum.map(fn [_, t | _] -> t end) |> Enum.uniq()

  def id_tokens(_), do: []

  @spec evidence_texts([map()]) :: [String.t()]
  def evidence_texts(events) when is_list(events) do
    CycleGrounding.evidence(events) ++ ok_params(chronological(events))
  end

  def evidence_texts(_), do: []

  defp chronological(events) do
    if Enum.all?(events, &is_integer(field(&1, :id))),
      do: Enum.sort_by(events, &field(&1, :id)),
      else: Enum.reverse(events)
  end

  defp ok_params(events) do
    {_, acc} =
      Enum.reduce(events, {nil, []}, fn e, {pending, acc} ->
        p = field(e, :payload) || %{}

        case to_string(field(e, :type)) do
          "tool_call" ->
            {p, acc}

          "tool_result" when is_map(pending) ->
            ok =
              field(p, :ok) == true and
                to_string(field(p, :tool)) == to_string(field(pending, :tool))

            {nil,
             if(ok,
               do: [
                 inspect(field(pending, :params), limit: :infinity, printable_limit: :infinity)
                 | acc
               ],
               else: acc
             )}

          _ ->
            {pending, acc}
        end
      end)

    Enum.reverse(acc)
  end

  defp job_events(nil), do: []

  defp job_events(job) do
    EventLog.recent("job:" <> job, 1000)
  rescue
    e ->
      Crane.FailSoft.record("audit_followup.job_events", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("audit_followup.job_events", {:exit, reason})
      []
  end

  @spec route(map(), keyword()) :: [map()]
  def route(verdict, opts \\ []) do
    mode = Keyword.get(opts, :mode, mode())
    b = board(opts)

    ctx = %{
      report: verdict.report,
      job: verdict.job,
      key: verdict.key,
      b: b,
      t: topics(opts),
      opts: opts
    }

    {rows, _filed} =
      verdict.lines
      |> Enum.sort_by(& &1.n)
      |> Enum.map_reduce([], fn line, filed ->
        {enacted, detail, filed} =
          if mode == :enact, do: perform(line, ctx, filed), else: {false, nil, filed}

        row = %{
          key: verdict.key,
          report: verdict.report,
          job_id: verdict.job,
          item: line.item,
          n: line.n,
          route: line.route,
          claimed: line[:claimed],
          enacted: enacted,
          detail: detail,
          would_route: if(mode == :enact, do: nil, else: would(line))
        }

        emit("followup_routed", row)
        {row, filed}
      end)

    if mode == :enact do
      decisions = Enum.filter(verdict.lines, &(&1.route in ["governance", "operator"]))
      if decisions != [], do: upsert_decision_item(verdict.report, decisions, b)
    end

    rows
  rescue
    e ->
      Logger.warning("[audit-followup] route failed: #{Exception.message(e)}")
      [%{route: "none:error", enacted: false, detail: Exception.message(e)}]
  end

  defp would(%{route: "same_as"} = l),
    do: "superseded into #{l.head}'s thread (provisional), a recurrence there"

  defp would(%{route: "done"}), do: "resolved (provisional)"

  defp would(%{route: "investigate"}),
    do: "a curiosity topic at priority 2 (or queued at the cap)"

  defp would(%{route: "build"}),
    do:
      "addressed to engineer" <>
        if(build_need?(), do: " and opened as a need for code-author", else: "")

  defp would(%{route: r}) when r in ["governance", "operator"],
    do: "listed on the report's decision item"

  defp would(l), do: "annotated unclear" <> if(l[:problem], do: " (#{l.problem})", else: "")

  defp annotation(line, ctx, extra \\ %{}) do
    %{"route" => line.route, "at" => now_iso(), "job" => ctx.job, "text" => line.text}
    |> then(fn m ->
      if line[:claimed],
        do: Map.merge(m, %{"claimed" => line.claimed, "reason" => line[:problem]}),
        else: m
    end)
    |> then(fn m ->
      if line[:grounded] != nil, do: Map.put(m, "grounded", line.grounded), else: m
    end)
    |> Map.merge(extra)
  end

  defp perform(%{route: "same_as"} = line, ctx, filed) do
    b = ctx.b

    case resolve_head(line.target, line.item, b.get) do
      {:ok, head} ->
        b.annotate.(line.item, "followup", annotation(line, ctx, %{"target" => head}))

        b.record_decision.(line.item, "superseded", %{
          "resolution" =>
            String.trim(
              "Same recommendation as #{head} (it stays open there); re-made by audit #{ctx.report}. #{line.text}"
            ),
          "decided_by" => "audit-followup (#{ctx.job})",
          "provisional" => true
        })

        h = b.get.(head) || %{}
        mine = b.get.(line.item) || %{}

        entry = %{
          "item" => line.item,
          "report" => ctx.report,
          "at" => now_iso(),
          "text" => clip(mine["description"] || "", @recurrence_chars)
        }

        b.annotate.(head, "recurrences", recurrences(h) ++ [entry])
        {true, "superseded into #{head}", filed}

      {:error, why} ->
        failed = Map.merge(line, %{route: "unclear", claimed: "same_as", problem: why})
        b.annotate.(line.item, "followup", annotation(failed, ctx, %{"target" => line.target}))
        {true, "unclear at routing: #{why}", filed}
    end
  end

  defp perform(%{route: "done"} = line, ctx, filed) do
    ctx.b.annotate.(line.item, "followup", annotation(line, ctx))

    ctx.b.record_decision.(line.item, "resolved", %{
      "resolution" => "#{line.text} (read in #{ctx.job})",
      "decided_by" => "audit-followup (#{ctx.job})",
      "provisional" => true
    })

    {true, "resolved (provisional)", filed}
  end

  defp perform(%{route: "investigate"} = line, ctx, filed) do
    {state, extra, filed} = file_topic(line.item, line.text, ctx.t, filed)
    ctx.b.annotate.(line.item, "followup", annotation(line, ctx, Map.put(extra, "state", state)))

    {true,
     "investigation #{state}#{if extra["topic_id"], do: " (#{extra["topic_id"]})", else: ""}",
     filed}
  end

  defp perform(%{route: "build"} = line, ctx, filed) do
    state =
      case ctx.b.address.(line.item, Crane.Principals.responsible(), %{
             "by" => "audit-followup",
             "mode" => "ask",
             "via" => ctx.job,
             "note" => clip(line.text, @recurrence_chars)
           }) do
        {:ok, _} -> "addressed to #{Crane.Principals.responsible()}"
        {:error, why} -> "not addressed: #{inspect(why)}"
        other -> "not addressed: #{inspect(other, limit: 5)}"
      end

    ctx.b.annotate.(line.item, "followup", annotation(line, ctx, %{"state" => state}))
    if build_need?(), do: build_need(line, ctx, ctx.opts)
    {true, state, filed}
  end

  defp perform(line, ctx, filed) do
    ctx.b.annotate.(line.item, "followup", annotation(line, ctx))

    {true,
     if(line.route in ["governance", "operator"], do: "on the decision item", else: "annotated"),
     filed}
  end

  @need_text_chars 360

  def build_need?, do: Application.get_env(:crane, :audit_followup_build_need, :trace) == :trace

  def build_need(line, ctx, opts \\ []) do
    {rid, n} = parse_id(line.item)
    kind = if Crane.Trace.kind?("gap:code"), do: "gap:code", else: "gap:check"
    key = "audit-rec:#{rid}-#{n}"
    rec = ctx.b.get.(line.item) || %{}

    text =
      clip(
        if(blank?(rec["description"]), do: line.text, else: rec["description"]),
        @need_text_chars
      )

    result =
      Keyword.get(opts, :trace_open, &Crane.Trace.open/2).(kind, %{
        key: key,
        text: text,
        written_by: "audit-followup",
        origin: need_origin(ctx, [rec["description"], line.text], opts),
        candidates: ["code-author"],
        source: %{
          "audit_rec" => line.item,
          "report" => rid,
          "triage_job" => ctx.job,
          "triage" => clip(line.text, @need_text_chars)
        }
      })

    emit("followup_need", %{
      item: line.item,
      report: ctx.report,
      kind: kind,
      key: key,
      result: need_result(result)
    })

    result
  rescue
    e ->
      Crane.FailSoft.record("audit_followup.build_need", e)

      emit("followup_need", %{
        item: line.item,
        report: ctx[:report],
        result: "error: " <> Exception.message(e)
      })

      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("audit_followup.build_need", {:exit, reason})
      {:error, :failed}
  end

  defp need_origin(ctx, texts, opts) do
    origin_of = Keyword.get(opts, :job_origin, &Crane.Trace.job_origin/1)
    cited = texts |> Enum.flat_map(&id_tokens/1) |> Enum.filter(&String.starts_with?(&1, "job-"))

    [ctx.job | cited]
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Enum.map(origin_of)
    |> Crane.Trace.least_trusted()
  end

  defp need_result({:ok, %{id: id}, how}), do: "#{how} #{id}"
  defp need_result(:off), do: "trace_mode off: nothing written"
  defp need_result(other), do: inspect(other, limit: 5) |> String.slice(0, 300)

  defp file_topic(item_id, question, t, filed) do
    open = open_audit_topics(t)

    if open == :unreadable or
         MapSet.size(MapSet.union(open, MapSet.new(filed))) >= max_open_topics() do
      {"queued", %{}, filed}
    else
      {rid, n} = parse_id(item_id)

      case t.add.(%{
             title: "Audit #{rid} rec #{n}: #{clip(question, @topic_title_chars)}",
             source: "auditor:#{rid}:#{n}",
             priority: 2,
             sub_claims: [question]
           }) do
        {:ok, id} -> {"filed", %{"topic_id" => id}, [id | filed]}
        {:duplicate, id} -> {"filed", %{"topic_id" => id, "adopted" => true}, [id | filed]}
        other -> {"not_filed", %{"reason" => inspect(other, limit: 5)}, filed}
      end
    end
  end

  defp open_audit_topics(t) do
    t.list.()
    |> Enum.filter(
      &(String.starts_with?(to_string(&1["source"]), "auditor:") and
          &1["status"] not in ["resolved", "abandoned"])
    )
    |> MapSet.new(& &1["topic_id"])
  rescue
    e ->
      Crane.FailSoft.record("audit_followup.open_audit_topics", e)
      :unreadable
  end

  defp upsert_decision_item(rid, lines, b) do
    id = "audit-followup-#{rid}"
    existing = b.get.(id)

    entries =
      ((existing && List.wrap(existing["lists"])) || [])
      |> Map.new(&{&1["item"], &1})
      |> Map.merge(
        Map.new(lines, fn l ->
          rec = b.get.(l.item) || %{}

          {l.item,
           %{
             "item" => l.item,
             "n" => l.n,
             "route" => l.route,
             "rec" => clip(rec["description"] || "", @decision_rec_chars),
             "text" => l.text
           }}
        end)
      )
      |> Map.values()
      |> Enum.sort_by(& &1["n"])

    description =
      entries
      |> Enum.map_join("\n", &"##{&1["n"]} [#{&1["route"]}] #{&1["rec"]} — triage: #{&1["text"]}")
      |> clip_block(@decision_chars)

    title = "Audit #{rid}: #{length(entries)} recommendation(s) need a decision"

    case existing do
      nil ->
        b.create.(%{
          "id" => id,
          "title" => title,
          "description" => description,
          "role" => "user",
          "channel" => "governance",
          "source_id" => "audit-followup:#{rid}",
          "tags" => ["audit", "decision"],
          "status" => "pending",
          "priority" => "normal",
          "lists" => entries
        })

      item ->
        if AddressBoard.terminal_status?(item["status"]), do: b.update_status.(id, "pending")
        b.annotate.(id, "title", title)
        b.annotate.(id, "description", description)
        b.annotate.(id, "lists", entries)
    end
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    mode = Keyword.get(opts, :mode, mode())

    case mode do
      :off ->
        %{disabled: "audit_followup_mode off", examined: 0}

      _ ->
        ensure_memo()
        load_state(opts)
        opts = Keyword.put(opts, :mode, mode)

        concluded =
          for {{:job, key}, _} <- :ets.tab2list(@memo), is_map(conclude(key, opts)), do: key

        {investigated, filed, closed} =
          if mode == :enact,
            do: {close_investigations(opts), file_queued(opts), self_close(opts)},
            else: {0, 0, 0}

        cands = candidates(opts)

        launched =
          if running_keys() == [],
            do: cands |> Enum.take(@max_per_tick) |> Enum.map(&launch(&1, opts)),
            else: []

        examined = board(opts).all.() |> Enum.count(&open_rec?/1)

        %{
          examined: examined,
          candidates: length(cands),
          concluded: length(concluded),
          launched: Enum.count(launched, &match?({:ok, _}, &1)),
          investigated: investigated,
          filed: filed,
          decision_items_closed: closed
        }
    end
  rescue
    e ->
      Logger.warning("[audit-followup] tick failed: #{Exception.message(e)}")
      %{error: Exception.message(e)}
  end

  @spec close_investigations(keyword()) :: non_neg_integer()
  def close_investigations(opts \\ []) do
    b = board(opts)

    waiting =
      b.all.()
      |> Enum.filter(
        &(open_rec?(&1) and followup(&1)["route"] == "investigate" and
            is_binary(followup(&1)["topic_id"]))
      )

    if waiting == [] do
      0
    else
      topics = topics(opts).list.() |> Map.new(&{&1["topic_id"], &1})

      cycles =
        Keyword.get(opts, :cycles_fn, fn -> EventLog.recent(@curiosity_stream, 2000) end).()

      text_fn = Keyword.get(opts, :text_fn, &Triage.result_text/1)

      Enum.count(waiting, fn item ->
        f = followup(item)
        topic = topics[f["topic_id"]]

        if topic && topic["status"] in ["resolved", "abandoned"] do
          job = last_cycle_job(cycles, f["topic_id"])
          result = if job, do: text_fn.(job)

          inv = %{
            "topic_id" => f["topic_id"],
            "status" => topic["status"],
            "outcome" => topic["last_completed_outcome"],
            "job" => job,
            "result" => if(is_binary(result), do: clip_block(result, @investigation_chars))
          }

          b.annotate.(
            item["id"],
            "followup",
            Map.merge(f, %{
              "route" => "investigated",
              "at" => now_iso(),
              "investigation" => inv,
              "investigated_from" => f["route"]
            })
          )

          emit("followup_investigated", %{
            item: item["id"],
            topic_id: f["topic_id"],
            status: topic["status"],
            outcome: topic["last_completed_outcome"],
            job: job
          })

          true
        else
          false
        end
      end)
    end
  rescue
    e ->
      Crane.FailSoft.record("audit_followup.close_investigations", e)
      0
  end

  defp last_cycle_job(cycles, topic_id) do
    cycles
    |> Enum.filter(
      &(to_string(field(&1, :type)) == "cycle_completed" and
          field(field(&1, :payload) || %{}, :topic_id) == topic_id)
    )
    |> chronological()
    |> List.last()
    |> case do
      nil -> nil
      e -> field(field(e, :payload), :job_id)
    end
  end

  @spec file_queued(keyword()) :: non_neg_integer()
  def file_queued(opts \\ []) do
    b = board(opts)
    t = topics(opts)

    b.all.()
    |> Enum.filter(
      &(open_rec?(&1) and followup(&1)["route"] == "investigate" and
          followup(&1)["state"] == "queued")
    )
    |> Enum.sort_by(&{followup(&1)["at"], &1["id"]})
    |> Enum.reduce({0, []}, fn item, {n, filed} ->
      f = followup(item)

      case file_topic(item["id"], f["text"] || "", t, filed) do
        {"queued", _, filed} ->
          {n, filed}

        {state, extra, filed} ->
          b.annotate.(item["id"], "followup", f |> Map.merge(extra) |> Map.put("state", state))
          {n + 1, filed}
      end
    end)
    |> elem(0)
  rescue
    e ->
      Crane.FailSoft.record("audit_followup.file_queued", e)
      0
  end

  @spec self_close(keyword()) :: non_neg_integer()
  def self_close(opts \\ []) do
    b = board(opts)

    b.all.()
    |> Enum.filter(
      &(String.starts_with?(to_string(&1["id"]), "audit-followup-") and
          not AddressBoard.terminal_status?(&1["status"]))
    )
    |> Enum.count(fn item ->
      listed = List.wrap(item["lists"])

      done? =
        listed != [] and
          Enum.all?(listed, fn e ->
            rec = b.get.(e["item"])
            rec == nil or AddressBoard.terminal_status?(rec["status"])
          end)

      if done? do
        b.record_decision.(item["id"], "resolved", %{
          "resolution" =>
            "Every recommendation listed here is decided (#{Enum.map_join(listed, ", ", & &1["item"])}).",
          "decided_by" => "audit-followup"
        }) == :ok
      else
        false
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("audit_followup.self_close", e)
      0
  end

  @spec evidence_lines([map()] | nil, DateTime.t()) :: String.t()
  def evidence_lines(items \\ nil, now \\ DateTime.utc_now()) do
    items = items || AddressBoard.all()
    recs = Enum.filter(items, &rec?/1)

    if recs == [] do
      "(none on file)"
    else
      heads = recs |> Enum.filter(&open_rec?/1) |> sort_heads()

      cutoff =
        now |> DateTime.add(-30 * 86_400, :second) |> DateTime.to_date() |> Date.to_iso8601()

      decided =
        Enum.filter(recs, fn r ->
          AddressBoard.terminal_status?(r["status"]) and
            to_string(r["decided_at"] || r["updated"] || "") >= cutoff
        end)

      merged = Enum.count(decided, &(followup(&1)["route"] == "same_as"))

      first =
        "A recommendation listed here is on file. Cite its item id instead of making it again, unless this audit adds evidence to it or disagrees with where it went."

      last = "decided since #{cutoff}: #{length(decided)} (#{merged} merged into an earlier one)"

      lines = Enum.map(heads, &evidence_line/1)
      budget = @evidence_budget - String.length(first) - String.length(last) - 80

      {shown, _} =
        Enum.reduce_while(Enum.with_index(lines), {[], 0}, fn {l, i}, {acc, used} ->
          size = String.length(l) + 1

          if i < @evidence_max_lines and used + size <= budget,
            do: {:cont, {[l | acc], used + size}},
            else: {:halt, {acc, used}}
        end)

      shown = Enum.reverse(shown)

      cut =
        if length(shown) < length(lines),
          do: [
            "…[#{length(lines) - length(shown)} more open, not shown: #{length(shown)} shown of #{length(lines)}]"
          ],
          else: []

      body = if heads == [], do: ["(none open)"], else: shown ++ cut

      Enum.join([first | body] ++ [last], "\n")
    end
  rescue
    e -> "(unavailable: #{Exception.message(e)})"
  end

  defp evidence_line(item) do
    recs = recurrences(item)
    k = length(recs)

    made =
      if k == 0,
        do: "first made #{item["created"] || "?"}",
        else:
          "first made #{item["created"] || "?"}; re-made #{k}× — last by #{List.last(recs)["report"]}"

    where =
      case followup(item) do
        %{"route" => r} -> r
        _ -> "not yet triaged"
      end

    "#{item["id"]} (#{made}) → #{where}: #{clip(item["description"] || "", @evidence_text_chars)}"
  end

  @spec load_state(keyword()) :: :ok
  def load_state(opts \\ []) do
    if memo_once(:loaded) do
      source = Keyword.get(opts, :source, &EventLog.recent/2)
      events = source.(@stream, 2000) |> chronological()
      now = DateTime.utc_now()

      concluded =
        for e <- events,
            to_string(field(e, :type)) in [
              "followup_verdict",
              "followup_halted",
              "followup_unreadable"
            ],
            j = field(field(e, :payload) || %{}, :job_id),
            is_binary(j),
            into: MapSet.new(),
            do: j

      halted =
        for e <- events,
            to_string(field(e, :type)) == "followup_halted",
            j = field(field(e, :payload) || %{}, :job_id),
            is_binary(j),
            into: MapSet.new(),
            do: j

      Enum.each(events, fn e ->
        p = field(e, :payload) || %{}
        key = field(p, :key)
        at = parse_at(field(p, :at) || field(e, :at))

        case to_string(field(e, :type)) do
          "followup_launched" when is_binary(key) ->
            job = field(p, :job_id)

            if at != nil and not MapSet.member?(halted, job),
              do: :ets.insert(@memo, {{:launched, key}, at})

            if at != nil and is_binary(job) and not MapSet.member?(concluded, job) and
                 DateTime.diff(now, at) < @job_timeout_s do
              items = field(p, :items) || []

              :ets.insert(
                @memo,
                {{:job, key},
                 %{
                   job: job,
                   since: at,
                   group: %{
                     key: key,
                     report: field(p, :report),
                     investigation: field(p, :investigation),
                     items: items
                   }
                 }}
              )
            end

          t
          when t in ["followup_halted", "followup_unreadable", "followup_verdict"] and
                 is_binary(key) ->
            n = field(p, :attempts) || 0
            :ets.insert(@memo, {{:attempts, key}, %{n: n, jobs: []}})

            if t == "followup_halted" and at,
              do:
                :ets.insert(
                  @memo,
                  {{:halted, key},
                   %{until: DateTime.add(at, Triage.halt_wait_s(max(n, 1)), :second)}}
                ),
              else: :ets.delete(@memo, {:halted, key})

          _ ->
            :ok
        end
      end)
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec running_keys() :: [String.t()]
  def running_keys do
    ensure_memo()
    for {{:job, key}, _} <- :ets.tab2list(@memo), do: key
  end

  defp running?(key), do: :ets.lookup(@memo, {:job, key}) != []

  def halted_until(key, now \\ DateTime.utc_now()) do
    ensure_memo()

    case :ets.lookup(@memo, {:halted, key}) do
      [{_, %{until: %DateTime{} = until}}] ->
        if DateTime.compare(until, now) == :gt, do: until, else: nil

      _ ->
        nil
    end
  end

  defp within_window?(key, now) do
    case :ets.lookup(@memo, {:launched, key}) do
      [{_, %DateTime{} = at}] -> DateTime.diff(now, at) < @window_days * 86_400
      _ -> false
    end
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

  defp memo_once(k), do: :ets.insert_new(@memo, {{:once, k}, true})

  @doc false
  def board(opts) do
    Map.merge(
      %{
        all: &AddressBoard.all/0,
        get: &AddressBoard.get/1,
        annotate: &AddressBoard.annotate/3,
        record_decision: &AddressBoard.record_decision/3,
        address: &AddressBoard.address/3,
        create: &AddressBoard.create/1,
        update_status: &AddressBoard.update_status/2
      },
      Keyword.get(opts, :board, %{})
    )
  end

  defp topics(opts),
    do:
      Map.merge(
        %{add: &CuriosityLoop.add_topic/1, list: &CuriosityLoop.list_topics/0},
        Keyword.get(opts, :topics, %{})
      )

  def clip(text, n) do
    t = squash(text)
    len = String.length(t)
    if len <= n, do: t, else: String.slice(t, 0, n) <> " …[+#{len - n} chars not shown]"
  end

  defp clip_block(text, n) do
    t = to_string(text)
    len = String.length(t)
    if len <= n, do: t, else: String.slice(t, 0, n) <> " …[+#{len - n} chars not shown]"
  end

  defp squash(nil), do: ""
  defp squash(text), do: text |> to_string() |> String.split() |> Enum.join(" ")

  defp blank?(t), do: not is_binary(t) or String.trim(t) == ""

  defp iso(%DateTime{} = d), do: DateTime.to_iso8601(d)
  defp iso(%NaiveDateTime{} = d), do: NaiveDateTime.to_iso8601(d)
  defp iso(nil), do: ""
  defp iso(s), do: to_string(s)

  defp parse_at(%DateTime{} = d), do: d
  defp parse_at(%NaiveDateTime{} = d), do: DateTime.from_naive!(d, "Etc/UTC")

  defp parse_at(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> d
      _ -> nil
    end
  end

  defp parse_at(_), do: nil

  defp now_iso, do: DateTime.to_iso8601(DateTime.utc_now())

  defp field(m, k) when is_map(m) and is_atom(k), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp field(_, _), do: nil

  defp emit(type, payload) do
    emitter = Application.get_env(:crane, :audit_followup_emitter, &EventLog.append/3)
    emitter.(@stream, type, Crane.JsonSafe.sanitize(Map.put(payload, :at, now_iso())))
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
