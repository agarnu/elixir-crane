# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace.Animation do
  @moduledoc """
  Decides whether a trace should trigger an automated actor activation, and records the
  launches and activations that result. For gap:need traces, triage skips work that is already
  running, traces triaged within the hold window, and traces that already have a recent
  launch. It also enforces per-hour and concurrency caps, holds orphaned traces that lack a
  ledger record, and emits an event for each outcome. Launch and activation state is kept in
  ETS tables that reset/0 clears. Errors are recorded through the fail-soft mechanism and
  returned as tagged tuples.
  - triage/3 evaluates an offer for a trace and returns {:ok, job_id} or a skip reason.
  - activate/3 checks that the actor has a soul, builds a job payload, and enqueues it.
  - recent_launch_for/3 and recent_launches/1 report launches within a time window.
  - frame_for/2, goal/2, and goal_max/0 determine the job frame and goal text.
  - evidence/1 extracts evidence from systemic_failure traces.
  """

  alias Crane.Governance.SpawnProposal.Triage
  alias Crane.Needs.SpawnPolicy
  alias Crane.Trace

  @launch_table :crane_trace_animation_launches
  @activation_table :crane_trace_activations
  @frame "triage"
  @goal_max 4000

  @spec triage(Trace.t(), map(), keyword()) ::
          {:ok, String.t()} | {:skip, atom()} | {:error, term()}
  def triage(trace, offer, opts \\ []) do
    ensure_table()
    now = Keyword.get(opts, :now, DateTime.utc_now())
    emit = Keyword.get(opts, :emit, &default_emit/2)
    p = Trace.params()
    actor = offer.chosen
    running = Keyword.get(opts, :running_fn, &Triage.running_keys/0).()
    activations = activations_running(now)
    launched_last_hour = recent_launches(now)
    window_days = Keyword.get(opts, :window_days, Triage.window_days())
    triaged_at = Keyword.get(opts, :triaged_fn, &default_triaged/1).(trace.key)
    own_launch = recent_launch_for(trace.id, window_days, now)

    base = %{
      trace_id: trace.id,
      kind: trace.kind,
      key: trace.key,
      actor: actor,
      frame: @frame,
      s: offer.s,
      tier: offer.chosen_tier,
      occasion: Keyword.get(opts, :occasion),
      cap_per_hour: p.animation_cap_per_hour,
      launched_last_hour: launched_last_hour,
      max_running: p.animation_max_running,
      running: length(running) + activations,
      mode: "enact"
    }

    cond do
      trace.kind != "gap:need" ->
        skip(emit, base, :not_a_need)

      trace.key in running ->
        skip(emit, base, :running)

      inside_window?(triaged_at, window_days, now) ->
        until = DateTime.add(triaged_at, window_days * 86_400, :second)
        Keyword.get(opts, :hold_fn, &default_hold/3).(trace.id, actor, until)
        skip(emit, Map.put(base, :held_until, DateTime.to_iso8601(until)), :triaged_recently)

      is_map(own_launch) ->
        skip(emit, Map.put(base, :own_launch, own_launch), :animated_recently)

      launched_last_hour >= p.animation_cap_per_hour ->
        skip(emit, base, :cap_per_hour)

      length(running) + activations >= p.animation_max_running ->
        skip(emit, base, :max_running)

      true ->
        case Keyword.get(opts, :record_fn, &record_for/1).(trace.key) do
          nil ->
            orphaned(emit, base, trace, offer, now, window_days, opts)

          record ->
            launch_opts =
              Keyword.take(opts, [:enqueue_fn, :soul_fn, :goal_fn, :pre_check, :follow, :builds]) ++
                [due: "trace:" <> trace.id]

            case Keyword.get(opts, :launch_fn, &Triage.launch/2).(record, launch_opts) do
              {:ok, job_id} ->
                :ets.insert(
                  @launch_table,
                  {{DateTime.to_unix(now, :millisecond), trace.id}, job_id}
                )

                emit.(
                  "trace_animated",
                  Map.merge(base, %{
                    job_id: job_id,
                    launched_last_hour: launched_last_hour + 1,
                    occasions: record[:occasions],
                    need: record[:need]
                  })
                )

                {:ok, job_id}

              {:error, reason} ->
                skip(
                  emit,
                  Map.put(base, :error, inspect(reason) |> String.slice(0, 200)),
                  :launch_failed
                )

                {:error, reason}
            end
        end
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.triage", e)
      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_animation.triage", {:exit, reason})
      {:error, :failed}
  end

  defp orphaned(emit, base, trace, offer, now, window_days, opts) do
    case orphan_until(trace.id, now) do
      %DateTime{} ->
        {:skip, :no_record}

      nil ->
        until = DateTime.add(now, window_days * 86_400, :second)
        Keyword.get(opts, :hold_fn, &default_hold/3).(trace.id, base.actor, until)
        :ets.insert(@launch_table, {{:orphan, trace.id}, DateTime.to_unix(until, :millisecond)})

        emit.("trace_orphaned", %{
          trace_id: trace.id,
          kind: trace.kind,
          key: trace.key,
          s: offer.s,
          chosen: base.actor,
          chosen_tier: offer.chosen_tier,
          tier_reached: tier_reached(offer.s),
          reason: "no_ledger_record",
          held_until: DateTime.to_iso8601(until)
        })

        skip(emit, Map.put(base, :held_until, DateTime.to_iso8601(until)), :no_record)
    end
  end

  defp orphan_until(trace_id, now) do
    case :ets.lookup(@launch_table, {:orphan, trace_id}) do
      [{_, ms}] ->
        if ms > DateTime.to_unix(now, :millisecond),
          do: DateTime.from_unix!(ms, :millisecond),
          else: nil

      _ ->
        nil
    end
  end

  defp tier_reached(s) when is_number(s) do
    Trace.tiers() |> Enum.filter(&Trace.fires?(s, Trace.theta_seed(&1))) |> List.last()
  end

  defp tier_reached(_), do: nil

  @spec recent_launch_for(String.t(), pos_integer(), DateTime.t()) :: map() | nil
  def recent_launch_for(trace_id, window_days, now \\ DateTime.utc_now()) do
    ensure_table()
    floor = DateTime.to_unix(now, :millisecond) - window_days * 86_400 * 1000

    case :ets.select(@launch_table, [
           {{{:"$1", trace_id}, :"$2"}, [{:is_integer, :"$1"}, {:>=, :"$1", floor}],
            [{{:"$1", :"$2"}}]}
         ]) do
      [] ->
        nil

      rows ->
        {ts, job} = List.last(rows)
        %{job_id: job, at: DateTime.from_unix!(ts, :millisecond) |> DateTime.to_iso8601()}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.recent_launch_for", e)
      nil
  end

  @spec recent_launches(DateTime.t()) :: non_neg_integer()
  def recent_launches(now \\ DateTime.utc_now()) do
    ensure_table()
    floor = DateTime.to_unix(now, :millisecond) - 3600 * 1000

    :ets.select_count(@launch_table, [
      {{{:"$1", :_}, :_}, [{:is_integer, :"$1"}, {:>=, :"$1", floor}], [true]}
    ])
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.recent_launches", e)
      0
  end

  def reset do
    ensure_table()
    :ets.delete_all_objects(@launch_table)
    :ets.delete_all_objects(@activation_table)
    :ok
  end

  @spec activate(Trace.t(), map(), keyword()) :: {:ok, String.t()} | {:error, term()}
  def activate(trace, offer, opts \\ []) do
    server = Keyword.get(opts, :server, Crane.Trace.Router)
    actor = offer.chosen
    base = Keyword.get(opts, :row_fields, %{})
    soul_fn = Keyword.get(opts, :soul_fn, &Crane.ExpertiseDirectoryServer.get_soul/1)
    enqueue_fn = Keyword.get(opts, :enqueue_fn, &enqueue/1)

    result =
      with :ok <- if(soul_fn.(actor) == nil, do: {:error, {:no_soul, actor}}, else: :ok),
           payload = job_payload(trace, actor, opts),
           {:ok, job_id} <- enqueue_fn.(payload) do
        {:ok, job_id, payload["max_steps"]}
      else
        {:error, _} = err -> err
        other -> {:error, other}
      end

    case result do
      {:ok, job_id, max_steps} ->
        GenServer.cast(
          server,
          {:activation_started, trace.id, actor, job_id, Map.put(base, :max_steps, max_steps)}
        )

        unless Keyword.get(opts, :follow, true) == false,
          do: spawn(fn -> follow(trace.id, job_id, opts) end)

        {:ok, job_id}

      {:error, reason} ->
        GenServer.cast(
          server,
          {:activation_failed, trace.id, actor, inspect(reason) |> String.slice(0, 200), base}
        )

        {:error, reason}
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.activate", e)

      safe_cast(
        opts,
        {:activation_failed, trace.id, offer.chosen,
         "raised: " <> String.slice(Exception.message(e), 0, 180),
         Keyword.get(opts, :row_fields, %{})}
      )

      {:error, :failed}
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_animation.activate", {:exit, reason})

      safe_cast(
        opts,
        {:activation_failed, trace.id, offer.chosen, "exit", Keyword.get(opts, :row_fields, %{})}
      )

      {:error, :failed}
  end

  defp safe_cast(opts, msg) do
    GenServer.cast(Keyword.get(opts, :server, Crane.Trace.Router), msg)
  rescue
    _ -> :ok
  end

  @spec job_payload(Trace.t(), String.t(), keyword()) :: map()
  def job_payload(trace, actor, opts \\ []) do
    channel = Trace.activation_channel(trace)
    frame = Keyword.get(opts, :frame) || frame_for(trace.kind, Keyword.get(opts, :tier))

    evidence = Keyword.get(opts, :evidence_fn, &evidence/1).(trace)

    %{
      "goal" =>
        goal(
          trace,
          opts
          |> Keyword.put(:evidence, evidence)
          |> Keyword.put(:frame, frame)
          |> Keyword.put(:channel, channel)
        ),
      "max_steps" => Keyword.get(opts, :max_steps, Crane.Trace.Router.frame_steps(trace.kind)),
      "channel" => channel,
      "actor_id" => actor,
      "dialogue" => false,
      "attribution" => %{role: :scheduled, channel: channel},
      "trace_activation" => %{
        "trace_id" => trace.id,
        "trace_kind" => trace.kind,
        "activation" => true,
        "frame" => frame
      }
    }
  end

  @spec frame_for(String.t(), atom() | nil) :: String.t()
  def frame_for("self_review", _tier), do: "self_review"
  def frame_for("routine", _tier), do: "routine"
  def frame_for(_kind, :closer), do: "closer"
  def frame_for(_kind, _tier), do: "single"

  defp enqueue(payload) do
    Crane.JobQueue.enqueue("llm_react", payload,
      handler: Crane.Jobs.LlmReact,
      max_steps: payload["max_steps"]
    )
  end

  @spec evidence(Trace.t()) :: {:ok, map()} | {:error, term()} | nil
  def evidence(%{kind: "systemic_failure", key: key}) when is_binary(key) do
    case String.split(key, ":", parts: 2) do
      [tool, class] when tool != "" and class != "" -> Crane.EventStats.tool_failures(tool, class)
      _ -> {:error, "key #{inspect(key)} is not <tool>:<class>"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  def evidence(_), do: nil

  @spec goal(Trace.t(), keyword()) :: String.t()
  def goal(trace, opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    id = trace.id

    attempted =
      case trace.attempted do
        [] ->
          "nobody yet"

        marks ->
          marks
          |> Enum.map(fn m ->
            who = mark(m, :actor)
            outcome = mark(m, :outcome)
            note = mark(m, :note)
            nothing = if mark(m, :found_nothing) == true, do: " (looked, found nothing)", else: ""

            "#{who}: #{outcome}#{nothing}" <>
              if(is_binary(note) and note != "", do: " — #{note}", else: "")
          end)
          |> Enum.join("; ")
      end

    build = fn shown ->
      """
      A trace is open: a need crane wrote down that nobody has acted on yet.
      - id: #{id}
      - kind: #{trace.kind}
      - key: #{trace.key}
      - text: #{shown}
      - open for: #{Float.round(Trace.open_hours(trace, now) * 1.0, 1)} h; raised #{1 + trace.recurrences} time(s); #{length(trace.waiting_on)} plan node(s) wait on it
      - detected by: #{if trace.detected_by == [], do: "(unknown)", else: Enum.join(trace.detected_by, ", ")}
      #{evidence_lines(trace, opts[:evidence])}- already tried: #{attempted}

      This trace is yours for this one job (claimed for you). Act on it with your own tools.
      #{frame_text(trace, opts[:frame], opts[:channel])}#{endings(opts[:frame], id, opts[:channel])}
      """
    end

    text = build.(trace.text || "(none)")

    cond do
      String.length(text) <= @goal_max ->
        text

      is_binary(trace.text) and String.length(trace.text) > 400 ->
        over = String.length(text) - @goal_max
        keep = max(String.length(trace.text) - over - 120, 200)

        shorter =
          build.(
            String.slice(trace.text, 0, keep) <>
              " [… #{String.length(trace.text) - keep} more characters of this text are not shown here; what follows is complete]"
          )

        if String.length(shorter) > @goal_max,
          do: String.slice(shorter, 0, @goal_max) <> " [… goal cut at #{@goal_max} chars]",
          else: shorter

      true ->
        String.slice(text, 0, @goal_max) <> " [… goal cut at #{@goal_max} chars]"
    end
  end

  defp endings("closer", id, channel) when channel != "activation_ext" do
    "After your close, pass_on or convene, call `done`. If none of the three fits, end with " <>
      "`claim_trace action=release trace=#{id} found_nothing=true note=<what you looked at and why you leave it>`."
  end

  defp endings(_frame, id, _channel) do
    "If you did NOT propose a product: end with `claim_trace action=close trace=#{id}` saying what you did and where the evidence is, or " <>
      "`claim_trace action=pass_on trace=#{id} to=<actor> why=<…>` if someone else is the right holder, or " <>
      "`claim_trace action=release trace=#{id} found_nothing=true note=<…>` if you looked and there is nothing to do or you cannot do it. " <>
      "Do not close a trace you did not act on. A close is a request: the runtime checks at the end of this job " <>
      "whether the job had an effect, and records it as your answer; the need itself is closed by its closer or a " <>
      "workshop confirming it, or at once when it is your own review or routine."
  end

  defp frame_paragraph(_frame, _id, "activation_ext"), do: ""
  defp frame_paragraph(nil, _id, _channel), do: ""

  defp frame_paragraph("self_review", id, _channel) do
    "The text above is the evidence card the runtime read from your own record. If it shows something to change " <>
      "in how you work, propose it with `evolve door=<soul|role|form|experiment> trace=#{id} product={…}` (the " <>
      "`evolve` tool's description names each door's fields): the runtime carries it to whoever decides, and " <>
      "closes this trace itself when the change is enacted; once `evolve` has accepted your product, end with `done`. " <>
      "A role document named `role` is your standing one, shown to you on every job (it replaces the one before " <>
      "it, so keep what still holds); under any other name it is a note you read only when you ask for it. " <>
      "If it shows nothing to change, end with `claim_trace action=release trace=#{id} found_nothing=true note=<…>`.\n"
  end

  defp frame_text(%{kind: "routine", key: key} = trace, "routine", channel)
       when is_binary(key) and channel != "activation_ext" do
    "The text above is a sequence of calls you repeat. If having the runtime make those calls for you before your " <>
      "job starts would do, propose exactly that: `evolve door=form trace=#{trace.id} product={\"key\": \"#{key}\", " <>
      "\"kind\": \"prefetch\"}` — two of your peers decide, the runtime embeds the form if they pass it and closes " <>
      "this trace itself. If a script others could run would do it better, `evolve door=script trace=#{trace.id} " <>
      "product={\"name\": …, \"runtime\": \"python\", \"source\": …, \"description\": …, \"capabilities\": […]}`. " <>
      "Once `evolve` has accepted your product, end with `done`. If neither would help, end with " <>
      "`claim_trace action=release trace=#{trace.id} found_nothing=true note=<why the routine should stay as it is>`.\n"
  end

  defp frame_text(trace, frame, channel), do: frame_paragraph(frame, trace.id, channel)

  defp frame_paragraph("routine", id, _channel) do
    "The text above is a sequence of calls you repeat. If a prefetch form or a published script would do it for " <>
      "you, propose it with `evolve door=<form|script> trace=#{id} product={…}` (the `evolve` tool's description " <>
      "names each door's fields): your peers decide, and the runtime closes this trace itself when it is enacted; " <>
      "once `evolve` has accepted your product, end with `done`.\n"
  end

  defp frame_paragraph("closer", id, _channel) do
    "You are this need's closer: nobody below you answered it, or someone answered and it waits on you to confirm " <>
      "(read `already tried` above). You may do one of three things.\n" <>
      "Decide it: if it is moot, a duplicate, already met or not actionable, close it with " <>
      "`evolve door=close trace=#{id} product={\"resolution\": \"moot|duplicate|already_met|not_actionable\", " <>
      "\"evidence\": \"<what shows it: a job, trace, change or event id, a path, a count>\"}` — you may close alone, " <>
      "and the need comes back as a new trace if it occurs again. Then end with `done`.\n" <>
      "Route it: if one actor can answer it, `claim_trace action=pass_on trace=#{id} to=<actor> why=<…>`.\n" <>
      "Raise it: if it needs several actors, `workshop action=convene trace=#{id} note=<why a group>` — the workshop " <>
      "then holds the trace and you take part in it; end this job with `done`.\n"
  end

  defp frame_paragraph(frame, id, _channel) when frame in ["single", "closer"] do
    "If what is needed is something durable (a script others can run, a change to your own soul or role notes, " <>
      "a form, a code change), propose it with `evolve door=<script|soul|role|form|code> trace=#{id} product={…}` " <>
      "(the `evolve` tool's description names each door's fields): the runtime carries it to the peers or the " <>
      "arbiter who decide, holds this trace for their decision and closes it itself when the change is enacted. " <>
      "Once `evolve` has accepted your product, end with `done`.\n" <>
      "If it needs more than one actor, convene the ones who can answer it: `workshop action=convene trace=#{id} " <>
      "note=<why a group>` — the workshop then holds the trace and you take part in it; end this job with `done`.\n"
  end

  defp frame_paragraph(_frame, _id, _channel), do: ""

  defp evidence_lines(%{key: key}, {:ok, %{count: n} = e}) when is_integer(n) and n > 0 do
    [tool, class] = String.split(key, ":", parts: 2)
    newest = e[:newest] || []

    shown =
      Enum.map_join(newest, ", ", fn r ->
        "#{r.job_id} (#{r.actor_id || "?"}, #{short_at(r.at)}#{if (r[:rows] || 1) > 1, do: ", #{r.rows} rows", else: ""})"
      end)

    more =
      if e.jobs > length(newest),
        do: " — the newest #{length(newest)} of #{e.jobs} jobs",
        else: ""

    "- the failure rows (read from the event store at launch: `tool_failed` with tool_name=#{tool}, failure_class=#{class}): " <>
      "#{n} row(s) in #{e.jobs} job(s) by #{e.actors} actor(s), #{short_at(e.first_at)} to #{short_at(e.last_at)}\n" <>
      "- the jobs#{more}: #{shown}\n" <>
      "- each job's record holds the failing call and what the tool returned: `job_record action=get job_id=<one of these ids>`\n"
  end

  defp evidence_lines(%{key: key}, {:ok, _}),
    do:
      "- the failure rows: the event store holds no `tool_failed` row for #{key} (read at launch)\n"

  defp evidence_lines(_trace, {:error, reason}),
    do:
      "- the failure rows could not be read at launch (#{inspect(reason) |> String.slice(0, 160)}): this is not a count of zero\n"

  defp evidence_lines(_, _), do: ""

  defp short_at(at) when is_binary(at) and byte_size(at) >= 16,
    do: String.slice(at, 0, 10) <> " " <> String.slice(at, 11, 5) <> "Z"

  defp short_at(_), do: "?"

  def goal_max, do: @goal_max

  defp mark(m, k), do: Map.get(m, k) || Map.get(m, Atom.to_string(k))

  @job_poll_ms 5_000

  @doc false
  def follow(trace_id, job_id, opts \\ []) do
    job_fn = Keyword.get(opts, :job_fn, &Crane.Governance.SpawnProposal.builder_outcome/1)

    deadline =
      System.monotonic_time(:millisecond) + Trace.params().activation_claim_ttl_seconds * 1000

    ended =
      Stream.repeatedly(fn ->
        r = job_fn.(job_id)

        cond do
          r != :running -> {:ended, r}
          System.monotonic_time(:millisecond) > deadline -> {:ended, :timeout}
          true -> Process.sleep(Keyword.get(opts, :follow_interval_ms, @job_poll_ms)) && nil
        end
      end)
      |> Enum.find(&(&1 != nil))

    {:ended, result} = ended
    conclude(trace_id, job_id, Keyword.put(opts, :job_result, result))
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.follow", e)
      :ok
  end

  @spec conclude(String.t(), String.t(), keyword()) :: {String.t(), map()} | :none
  def conclude(trace_id, job_id, opts \\ []) do
    server = Keyword.get(opts, :server, Crane.Trace.Router)
    entry = activation_by_job(trace_id, job_id)
    actor = Keyword.get(opts, :actor) || (entry && entry.actor)

    result =
      Keyword.get_lazy(opts, :job_result, fn ->
        Keyword.get(opts, :job_fn, &Crane.Governance.SpawnProposal.builder_outcome/1).(job_id)
      end)

    trace = Keyword.get(opts, :trace_fn, &Crane.Trace.Router.get/1).(trace_id)
    ending = entry && entry[:ending]

    {outcome, detail} =
      cond do
        not is_binary(actor) ->
          {"unknown_activation", %{}}

        ending in ["passed_on", "released"] ->
          {ending, %{}}

        trace == nil ->
          {"closed_by_runtime", %{}}

        Trace.held?(trace) and String.starts_with?(to_string(trace.claimed_by), "workshop:") ->
          {"convened",
           %{workshop: String.replace_prefix(to_string(trace.claimed_by), "workshop:", "")}}

        (change = pending_change(trace_id, actor, opts)) != nil ->
          {"awaiting_door",
           %{
             close_requested: is_map(close_request(trace, actor)),
             change_id: change_field(change, :id),
             door: change_field(change, :door),
             change_status: to_string(change_field(change, :status))
           }}

        is_map(close_request(trace, actor)) ->
          concluded_close(job_id, actor, trace, close_request(trace, actor), result, opts)

        failed?(result) ->
          failed_ending(job_id, result, %{}, opts)

        true ->
          {"no_effect", %{ending_call: false, job: job_summary(result)}}
      end

    if is_binary(actor),
      do:
        GenServer.cast(server, {:activation_concluded, trace_id, actor, job_id, outcome, detail})

    {outcome, detail}
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.conclude", e)
      :none
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_animation.conclude", {:exit, reason})
      :none
  end

  @pending_statuses ~w(proposed deciding passed enacted)
  defp pending_change(trace_id, actor, opts) do
    Keyword.get(opts, :changes_fn, &Crane.Evolution.Ledger.for_trace/1).(trace_id)
    |> List.wrap()
    |> Enum.find(fn c ->
      is_map(c) and change_field(c, :by) == actor and
        to_string(change_field(c, :status)) in @pending_statuses
    end)
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.pending_change", e)
      nil
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_animation.pending_change", {:exit, reason})
      nil
  end

  defp change_field(c, :by),
    do: Map.get(c, :by) || Map.get(c, "by") || Map.get(c, :proposer) || Map.get(c, "proposer")

  defp change_field(c, k), do: Map.get(c, k) || Map.get(c, Atom.to_string(k))

  defp concluded_close(job_id, actor, trace, req, result, opts) do
    effects = Keyword.get(opts, :effects_fn, &effects/1).(job_id)
    closers = Keyword.get_lazy(opts, :closers, &Trace.closers/0)

    cond do
      effects != [] and (actor in closers or Trace.own_need?(trace, actor)) ->
        {"closed",
         %{
           resolution: %{
             by: actor,
             job_id: job_id,
             text: req[:resolution],
             evidence: req[:evidence],
             verified_by: "job_effect",
             effects: summarize(effects)
           }
         }}

      effects != [] ->
        {"answered",
         %{
           close_requested: true,
           note: answer_note(req),
           job_id: job_id,
           effects: summarize(effects)
         }}

      failed?(result) ->
        failed_ending(job_id, result, %{close_requested: true}, opts)

      true ->
        {"no_effect", %{close_requested: true}}
    end
  end

  @answer_note_max 400
  defp answer_note(req) do
    text =
      [req[:resolution], req[:evidence] && "evidence: #{req[:evidence]}"]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" | ")

    if String.length(text) > @answer_note_max,
      do: String.slice(text, 0, @answer_note_max) <> " [… cut at #{@answer_note_max} chars]",
      else: text
  end

  defp close_request(trace, actor) do
    case Map.get(trace, :close_request) do
      %{actor: ^actor} = req -> req
      %{"actor" => ^actor} = req -> Map.new(req, fn {k, v} -> {String.to_atom(k), v} end)
      _ -> nil
    end
  end

  defp failed_ending(job_id, result, detail, opts) do
    case Keyword.get(opts, :halt_fn, &Crane.Jobs.Ending.halt_of/1).(job_id) do
      %{halt: halt, step: step} = h ->
        outcome = if Crane.Jobs.Ending.never_ran?(h), do: "never_ran", else: "interrupted"

        {outcome,
         Map.merge(detail, %{
           job: job_summary(result),
           halt: to_string(halt),
           halt_step: step,
           note: Crane.Jobs.Ending.describe(h)
         })}

      _ ->
        {"job_failed", Map.put(detail, :job, job_summary(result))}
    end
  end

  defp failed?(:timeout), do: true
  defp failed?({:done, :no_ending, _}), do: true
  defp failed?({:error, _}), do: true
  defp failed?(_), do: false

  defp job_summary({:done, status, _text}), do: %{status: to_string(status)}
  defp job_summary(other), do: %{status: inspect(other) |> String.slice(0, 80)}

  defp summarize(effects) do
    effects
    |> Enum.take(5)
    |> Enum.map(&Map.take(&1, [:tool, :step, :source]))
    |> then(&%{count: length(effects), first: &1})
  end

  @spec effects(String.t(), keyword()) :: [map()]
  def effects(job_id, opts \\ []) do
    turns = Keyword.get(opts, :turns_fn, &Crane.ContextBuffer.get/1).(job_id) || []
    manifest_fn = Keyword.get(opts, :manifest_fn, &Crane.Permissions.manifest_for/1)
    lineage_fn = Keyword.get(opts, :lineage_fn, &lineage_entries/1)

    calls =
      turns
      |> Enum.with_index()
      |> Enum.flat_map(fn {turn, idx} ->
        with "tool_call" <- fetch(turn, :role),
             tool when is_binary(tool) and tool not in ["claim_trace", "done"] <-
               fetch(fetch(turn, :meta) || %{}, :tool_name),
             true <- landed?(turns, idx),
             {:ok, m} <- manifest_fn.(tool),
             false <- Crane.Tool.Manifest.read_only?(m, call_params(turn)) do
          [%{tool: tool, step: fetch(fetch(turn, :meta) || %{}, :step), source: "tool_call"}]
        else
          _ -> []
        end
      end)

    lineage =
      lineage_fn.(job_id)
      |> Enum.filter(&(&1[:job_id] == job_id and &1[:tool] != "claim_trace"))
      |> Enum.map(&%{tool: &1[:tool], step: &1[:step], source: "lineage_effect"})

    calls ++ lineage
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.effects", e)
      []
  end

  defp lineage_entries(job_id) do
    meta = Crane.ContextBuffer.get_job_meta(job_id) || %{}
    Crane.Jobs.LineageEffects.entries(Crane.Jobs.LineageEffects.root_for(meta, job_id))
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.lineage_entries", e)
      []
  end

  defp landed?(turns, idx) do
    turns
    |> Enum.drop(idx + 1)
    |> Enum.reduce_while(false, fn turn, _ ->
      case fetch(turn, :role) do
        "observation" ->
          content = fetch(turn, :content)
          {:halt, is_map(content) and fetch(content, :ok) == true}

        "tool_call" ->
          {:halt, false}

        _ ->
          {:cont, false}
      end
    end)
  end

  defp call_params(turn) do
    case fetch(turn, :content) do
      %{} = c ->
        fetch(c, :params) || %{}

      b when is_binary(b) ->
        case Jason.decode(b) do
          {:ok, %{"params" => p}} when is_map(p) -> p
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  defp fetch(m, k) when is_map(m) and is_atom(k), do: Map.get(m, k, Map.get(m, Atom.to_string(k)))
  defp fetch(_, _), do: nil

  def note_activation(trace_id, actor, attrs \\ %{}) do
    ensure_table()
    at_ms = Map.get(attrs, :at_ms, System.system_time(:millisecond))

    entry =
      Map.merge(
        %{trace_id: trace_id, actor: actor, job_id: nil, at_ms: at_ms, ended: false, ending: nil},
        attrs
      )

    :ets.insert(@activation_table, {{trace_id, actor}, entry})
    :ets.insert(@launch_table, {{at_ms, trace_id}, Map.get(attrs, :job_id) || :pending})
    :ok
  end

  def stamp_activation(trace_id, actor, job_id) do
    case activation_for(trace_id, actor) do
      nil ->
        :ok

      entry ->
        :ets.insert(@activation_table, {{trace_id, actor}, %{entry | job_id: job_id}})
        :ets.insert(@launch_table, {{entry.at_ms, trace_id}, job_id})
        :ok
    end
  end

  def drop_activation(trace_id, actor) do
    case activation_for(trace_id, actor) do
      nil ->
        :ok

      entry ->
        :ets.delete(@launch_table, {entry.at_ms, trace_id})
        :ets.delete(@activation_table, {trace_id, actor})
        :ok
    end
  end

  def forget_activation(trace_id, actor) do
    ensure_table()
    :ets.delete(@activation_table, {trace_id, actor})
    :ok
  end

  def mark_activation(trace_id, actor, fields) do
    case activation_for(trace_id, actor) do
      nil ->
        :ok

      entry ->
        :ets.insert(@activation_table, {{trace_id, actor}, Map.merge(entry, fields)})
        :ok
    end
  end

  def note_ending(trace_id, actor, ending) do
    case activation_for(trace_id, actor) do
      %{ended: false} = entry ->
        :ets.insert(@activation_table, {{trace_id, actor}, %{entry | ending: ending}})
        :ok

      _ ->
        :ok
    end
  end

  def activation_for(trace_id, actor) do
    ensure_table()

    case :ets.lookup(@activation_table, {trace_id, actor}) do
      [{_, e}] -> e
      _ -> nil
    end
  rescue
    _ -> nil
  end

  def activation_by_job(trace_id, job_id) do
    ensure_table()

    :ets.match_object(@activation_table, {{trace_id, :_}, :_})
    |> Enum.map(&elem(&1, 1))
    |> Enum.find(&(&1.job_id == job_id))
  rescue
    _ -> nil
  end

  def activated_recently(trace_id, actor, now \\ DateTime.utc_now()) do
    case activation_for(trace_id, actor) do
      %{at_ms: at} = e ->
        if DateTime.to_unix(now, :millisecond) - at < Triage.window_days() * 86_400_000,
          do: e,
          else: nil

      _ ->
        nil
    end
  end

  def activations_running(now \\ DateTime.utc_now()) do
    ensure_table()

    floor =
      DateTime.to_unix(now, :millisecond) - Trace.params().activation_claim_ttl_seconds * 1000

    :ets.select_count(@activation_table, [
      {{:_, %{ended: false, at_ms: :"$1"}}, [{:>=, :"$1", floor}], [true]}
    ])
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.activations_running", e)
      0
  end

  def skip_noted?(trace_id, actor, reason) do
    ensure_table()
    not :ets.insert_new(@activation_table, {{:skip, trace_id, actor, reason}, true})
  rescue
    _ -> false
  end

  defp record_for(key) do
    clusters = SpawnPolicy.clusters()
    Enum.find(clusters, &(&1.key == key)) || Enum.find(clusters, &(key in List.wrap(&1[:keys])))
  rescue
    e ->
      Crane.FailSoft.record("trace_animation.record_for", e)
      nil
  end

  defp inside_window?(%DateTime{} = at, days, now),
    do: DateTime.diff(now, at, :second) < days * 86_400

  defp inside_window?(_, _, _), do: false

  defp skip(emit, base, reason) do
    emit.("trace_animation_skipped", Map.put(base, :reason, Atom.to_string(reason)))
    {:skip, reason}
  end

  defp default_hold(trace_id, actor, until), do: Crane.Trace.Router.hold(trace_id, actor, until)

  defp default_triaged(key) do
    Triage.ensure_triaged_loaded()
    Triage.last_triaged(key)
  end

  defp default_emit(type, payload),
    do: Crane.EventLog.append(Trace.stream(), type, Crane.JsonSafe.sanitize(payload))

  def ensure_table do
    if :ets.whereis(@launch_table) == :undefined,
      do: :ets.new(@launch_table, [:named_table, :public, :ordered_set])

    if :ets.whereis(@activation_table) == :undefined,
      do: :ets.new(@activation_table, [:named_table, :public, :set])

    :ok
  rescue
    ArgumentError -> :ok
  end
end
