# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.RoutineTier do
  @moduledoc """
  Decides, for each job, whether a configured routine-tier form applies. A job whose goal
  matches a form's prefix runs on either its launched routing profile or the form's routine
  tier. Arm assignment is a deterministic hash of the form key and job id against the form's
  audit share. The routine arm falls back to the launched profile on an edge such as a failed
  LLM call, a tool outside the form's list, or exceeding the step limit. Each arm assignment
  is written to the event log, and a periodic audit aggregates recent jobs per form into arm
  statistics, writing fault records when a relaxed run fails where the prior tier passed.
  Reruns can be marked to hold the launched tier, and forms listed in configuration are
  reconciled into the form store.
  - step/6 picks the profile for a job.
  - edge/3 names the first condition that forces escalation.
  - rerun_payload/3 marks a rerun to hold its tier.
  - audit/2 and tick/1 produce the windowed readout.
  """

  require Logger

  alias Crane.Improvement.{RoutineForm, RoutineProfile, RoutineShapes}

  @kind "tier"
  @tos ["stronger", "routine"]
  @arm_row "routine_tier_arm"
  @audit_row "routine_tier_audit"
  @n5 "improvement:n5"
  @ignored_tools ["done", "__llm__"]
  @defaults %{audit_share: 0.25, window_days: 30, read_limit: 2_000}
  @memo_read 500

  def params, do: Map.merge(@defaults, Map.new(Application.get_env(:crane, :routine_tier, [])))

  @spec mode() :: :observe | :off
  def mode do
    case Application.get_env(:crane, :routine_tier_audit_mode, :off) do
      m when m in [:observe, "observe"] -> :observe
      _ -> :off
    end
  end

  @spec check_spec(term(), map()) :: {:ok, map()} | {:error, atom()}
  def check_spec(spec, attrs) do
    s = normalize_spec(spec)

    cond do
      is_nil(s) ->
        {:error, :bad_spec}

      not (is_number(s.audit_share) and s.audit_share > 0.0 and s.audit_share < 1.0) ->
        {:error, :no_audit_share}

      not match?(%{} = ev when map_size(ev) > 0, Map.get(attrs, :evidence)) ->
        {:error, :no_evidence}

      true ->
        {:ok, s}
    end
  end

  @spec normalize_spec(term()) :: map() | nil
  def normalize_spec(spec) when is_map(spec) do
    g = fn k -> Map.get(spec, k, Map.get(spec, Atom.to_string(k))) end
    tools = g.(:tools)
    step_limit = g.(:step_limit)
    from = g.(:from) || "as_launched"
    outcome = normalize_outcome(g.(:outcome))

    with true <- g.(:to) in @tos,
         true <- is_binary(from),
         true <-
           is_list(tools) and tools != [] and Enum.all?(tools, &(is_binary(&1) and &1 != "")),
         true <- is_nil(step_limit) or (is_integer(step_limit) and step_limit > 0),
         true <- outcome != :bad do
      %{
        from: from,
        to: g.(:to),
        audit_share: g.(:audit_share),
        tools: Enum.uniq(tools),
        step_limit: step_limit,
        outcome: outcome
      }
    else
      _ -> nil
    end
  end

  def normalize_spec(_), do: nil

  defp normalize_outcome(nil), do: nil

  defp normalize_outcome(o) when is_map(o) do
    g = fn k -> Map.get(o, k, Map.get(o, Atom.to_string(k))) end
    bad = g.(:bad_labels) || []

    if Enum.all?([g.(:event), g.(:job_field), g.(:label_field)], &(is_binary(&1) and &1 != "")) and
         is_list(bad) and
         Enum.all?(bad, &is_binary/1),
       do: %{
         event: g.(:event),
         job_field: g.(:job_field),
         label_field: g.(:label_field),
         bad_labels: bad
       },
       else: :bad
  end

  defp normalize_outcome(_), do: :bad

  @spec arm(String.t(), String.t(), number()) :: :audit | :relaxed
  def arm(key, job_id, audit_share) do
    if :erlang.phash2({key, job_id}, 10_000) < round(audit_share * 10_000),
      do: :audit,
      else: :relaxed
  end

  @spec step(String.t(), map(), list(), integer(), String.t() | nil, keyword()) ::
          {atom() | nil, String.t() | nil}
  def step(job_id, payload, turns, step, profile_shape, opts \\ []) do
    launched = {field(payload, :routing_profile), profile_shape}
    caller = Crane.Discovery.Habit.caller(field(payload, :actor_id), field(payload, :channel))

    case Keyword.get(opts, :keys_fn, &RoutineForm.keys_in(&1, @kind)).(caller) do
      [] -> launched
      keys -> decide(job_id, payload, turns, step, profile_shape, keys, launched, opts)
    end
  rescue
    e ->
      Crane.FailSoft.record("routine_tier.step", e)
      {field(payload, :routing_profile), profile_shape}
  catch
    kind, reason ->
      Crane.FailSoft.record("routine_tier.step", {kind, reason})
      {field(payload, :routing_profile), profile_shape}
  end

  defp decide(job_id, payload, turns, step, shape, keys, {profile, _} = launched, opts) do
    goal = field(payload, :goal) || ""

    with {key, %{spec: %{} = spec}} <-
           keys |> Enum.sort_by(&elem(&1, 0)) |> Enum.find(&instance?(&1, goal)),
         true <- changes?(spec, profile, shape) do
      held? = field(payload, :routine_tier) == "hold"
      arm = if held?, do: :held, else: arm(key, job_id, spec.audit_share)
      note_arm(job_id, key, arm, spec, shape, profile, payload, opts)

      cond do
        arm != :relaxed -> launched
        escalated?(job_id, key, turns, step, spec, opts) -> launched
        spec.to == "routine" -> {nil, nil}
        true -> {profile, nil}
      end
    else
      _ -> launched
    end
  end

  defp instance?({_key, form}, goal) do
    case RoutineForm.normalize_guard(Map.get(form, :guard)) do
      %{goal_prefix: prefix} -> String.starts_with?(goal, prefix)
      nil -> false
    end
  end

  @doc false
  def changes?(%{to: to}, profile, shape),
    do: not is_nil(shape) or (to == "routine" and not is_nil(profile))

  defp note_arm(job_id, key, arm, spec, shape, profile, payload, opts) do
    pk = {__MODULE__, :arm, job_id}

    unless Process.get(pk) do
      Process.put(pk, arm)
      append = Keyword.get(opts, :append, &Crane.EventLog.append/3)

      append.("job:" <> job_id, @arm_row, %{
        key: key,
        arm: Atom.to_string(arm),
        from: spec.from,
        to: spec.to,
        audit_share: spec.audit_share,
        scope: Keyword.get_lazy(opts, :scope, fn -> safe_scope(job_id) end),
        shape: shape,
        profile: profile && to_string(profile),
        rerun_of: if(arm == :held, do: field(payload, :routine_tier_from))
      })

      if arm == :relaxed,
        do:
          Keyword.get(opts, :applied_fn, &RoutineForm.applied(&1, @kind, &2, "relaxed")).(
            key,
            job_id
          )
    end
  end

  defp escalated?(job_id, key, turns, step, spec, opts) do
    pk = {__MODULE__, :escalated, job_id}

    cond do
      Process.get(pk) ->
        true

      reason = edge(turns, step, spec) ->
        Process.put(pk, reason)

        already? =
          Keyword.get(opts, :escalated_fn, &RoutineForm.escalated?(&1, @kind, &2)).(key, job_id)

        unless already?,
          do:
            Keyword.get(
              opts,
              :escalate_fn,
              &RoutineForm.escalate(&1, @kind, &2, &3, to: "as_launched")
            ).(key, job_id, reason)

        true

      true ->
        false
    end
  end

  @spec edge(list(), integer(), map()) :: String.t() | nil
  def edge(turns, step, spec) do
    tools = spec_get(spec, :tools) || []

    Enum.find_value(turns || [], fn turn -> turn_edge(turn, tools) end) ||
      case spec_get(spec, :step_limit) do
        n when is_integer(n) and is_integer(step) and step > n -> "past_step_limit"
        _ -> nil
      end
  end

  defp turn_edge(%{role: role, meta: meta}, tools) when is_map(meta) do
    tool = Map.get(meta, :tool_name) || Map.get(meta, "tool_name")
    fc = Map.get(meta, :failure_class) || Map.get(meta, "failure_class")

    cond do
      role == "tool_call" and tool == "__llm__" and not is_nil(fc) ->
        "llm_failure:#{fc}"

      tool == "done" and not is_nil(fc) ->
        "done_sent_back:#{fc}"

      role == "tool_call" and is_binary(tool) and tool not in @ignored_tools and tool not in tools ->
        "off_routine_tool:#{tool}"

      true ->
        nil
    end
  end

  defp turn_edge(_, _), do: nil

  defp spec_get(spec, k), do: Map.get(spec, k, Map.get(spec, Atom.to_string(k)))

  @spec rerun_payload(map(), String.t() | nil, keyword()) :: map()
  def rerun_payload(payload, prior_job_id, opts \\ [])

  def rerun_payload(payload, prior_job_id, opts)
      when is_map(payload) and is_binary(prior_job_id) do
    caller = Crane.Discovery.Habit.caller(field(payload, :actor_id), field(payload, :channel))

    with [_ | _] = keys <- Keyword.get(opts, :keys_fn, &RoutineForm.keys_in(&1, @kind)).(caller),
         %{} = arm_row <- Keyword.get(opts, :arm_fn, &first_arm_row/1).(prior_job_id),
         "relaxed" <- arm_row["arm"] || arm_row[:arm],
         key when is_binary(key) <- arm_row["key"] || arm_row[:key],
         true <- Enum.any?(keys, &(elem(&1, 0) == key)) do
      unless Keyword.get(opts, :escalated_fn, &RoutineForm.escalated?(&1, @kind, &2)).(
               key,
               prior_job_id
             ),
             do:
               Keyword.get(
                 opts,
                 :escalate_fn,
                 &RoutineForm.escalate(&1, @kind, &2, &3, to: "rerun")
               ).(key, prior_job_id, "output_check")

      payload |> Map.put("routine_tier", "hold") |> Map.put("routine_tier_from", prior_job_id)
    else
      _ -> payload
    end
  rescue
    e ->
      Crane.FailSoft.record("routine_tier.rerun_payload", e)
      payload
  end

  def rerun_payload(payload, _prior, _opts), do: payload

  @doc false
  def first_arm_row(job_id) do
    "job:#{job_id}"
    |> Crane.EventLog.recent(2_000)
    |> Enum.filter(&(&1[:type] == @arm_row))
    |> Enum.min_by(&(&1[:id] || 0), fn -> nil end)
    |> then(&(&1 && &1.payload))
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def audit_sql do
    """
    WITH arm AS (
      SELECT DISTINCT ON (s.stream_uuid) s.stream_uuid st, e.data d, e.created_at at
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id AND se.original_stream_id = se.stream_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.event_type = 'routine_tier_arm' AND e.created_at >= $2::text::timestamptz AND e.data->>'key' = $1
      ORDER BY s.stream_uuid, se.stream_version
    ),
    ev AS (
      SELECT s.stream_uuid st, e.event_type t, e.data d, se.stream_version v
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id AND se.original_stream_id = se.stream_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE s.stream_uuid IN (SELECT st FROM arm)
        AND e.event_type IN ('done', 'error', 'killed', 'vendor_llm_call', 'routine_form_escalated', 'infrastructure_halt')
    ),
    agg AS (
      SELECT st,
        jsonb_agg(jsonb_build_object('type', t, 'done_status', d->'done_status', 'halted', d->'halted', 'steps', d->'steps',
                                     'result_head', left(d->>'result', 300))
                  ORDER BY v DESC)
          FILTER (WHERE t IN ('error', 'killed') OR (t = 'done' AND d ? 'steps')) terminal,
        jsonb_agg(jsonb_build_object('profile', d->>'profile', 'model', d->>'model') ORDER BY v)
          FILTER (WHERE t = 'vendor_llm_call' AND d->>'class' = 'planner') planner_calls,
        (array_agg(d->>'reason' ORDER BY v) FILTER (WHERE t = 'routine_form_escalated' AND d->>'form' = 'tier'))[1] escalation,
        coalesce(bool_or(t = 'infrastructure_halt'), false) infra_halted
      FROM ev GROUP BY st
    ),
    outc AS (
      SELECT DISTINCT ON (e.data->>$4::text) e.data->>$4::text job_id, e.data->>$5::text label
      FROM eventstore.events e
      WHERE $3::text <> '' AND e.event_type = $3::text AND e.created_at >= $2::text::timestamptz
      ORDER BY e.data->>$4::text, e.created_at DESC
    )
    SELECT substr(a.st, 5) job_id, a.d->>'arm' arm, a.d->>'scope' scope, a.d->>'rerun_of' rerun_of, a.at arm_at,
      coalesce(g.terminal, '[]'::jsonb) terminal, coalesce(g.planner_calls, '[]'::jsonb) planner_calls,
      g.escalation, o.label, coalesce(g.infra_halted, false) infra_halted
    FROM arm a LEFT JOIN agg g USING (st) LEFT JOIN outc o ON o.job_id = substr(a.st, 5)
    ORDER BY a.at
    LIMIT $6::int
    """
  end

  @columns ~w(job_id arm scope rerun_of arm_at terminal planner_calls escalation label infra_halted)

  @spec read_jobs(String.t(), DateTime.t(), map() | nil, pos_integer()) ::
          {:ok, [map()]} | {:error, term()}
  def read_jobs(key, since, outcome, limit) do
    o = outcome || %{event: "", job_field: "job_id", label_field: "label"}
    args = [key, DateTime.to_iso8601(since), o.event, o.job_field, o.label_field, limit]

    case Crane.Repo.query(audit_sql(), args, timeout: 60_000) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &(@columns |> Enum.zip(&1) |> Map.new()))}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec audit({String.t(), map()}, keyword()) :: {:ok, map()} | {:error, term()}
  def audit({key, %{spec: spec}}, opts \\ []) do
    p = Keyword.get(opts, :params, params())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = DateTime.add(now, -p.window_days, :day)
    outcome = spec[:outcome]

    case Keyword.get(opts, :jobs_fn, &read_jobs/4).(key, since, outcome, p.read_limit) do
      {:ok, raw} ->
        jobs = Enum.map(raw, &job_from_raw(&1, opts))
        faults = derive_faults(key, jobs, outcome, opts)

        row =
          if Keyword.get(opts, :row, true) do
            r = audit_row(key, jobs, outcome, faults, p, since, now, opts)
            Keyword.get(opts, :append, &Crane.EventLog.append/3).(@n5, @audit_row, r)
            r
          end

        {:ok, %{jobs: length(jobs), faults_written: length(faults), row: row}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp job_from_raw(r, opts) do
    terminal = decode(r["terminal"]) || []
    ok_fn = Keyword.get(opts, :job_ok_fn, fn _id, t -> job_ok_from_terminal(t) end)
    final = Enum.find(terminal, &(&1["type"] == "done"))
    halted? = Enum.any?(terminal, &halted_row?/1)

    %{
      job_id: r["job_id"],
      arm: r["arm"],
      probe?: not Crane.Context.Provenance.counts?(r["scope"], :experience),
      rerun_of: r["rerun_of"],
      ok?: not halted? and ok_fn.(r["job_id"], terminal),
      halted?: halted?,
      infra_halted?: r["infra_halted"] == true,
      steps: final && final["steps"],
      planner_calls: decode(r["planner_calls"]) || [],
      escalation: r["escalation"],
      label: r["label"]
    }
  end

  defp halted_row?(%{"halted" => true}), do: true

  defp halted_row?(%{"type" => "done", "result_head" => r} = row) when is_binary(r),
    do: Map.get(row, "halted") == nil and r =~ "halted: true"

  defp halted_row?(_), do: false

  @doc false
  def job_ok_from_terminal(terminal) do
    events = Enum.map(terminal, &%{type: &1["type"], payload: Map.delete(&1, "type")})

    not Enum.any?(terminal, &halted_row?/1) and
      match?(
        {:success, _},
        Crane.Orchestrator.PlanStore.job_outcome("audit", fn _, _ -> events end)
      )
  rescue
    _ -> false
  end

  defp decode(v) when is_list(v), do: v

  defp decode(v) when is_binary(v) do
    case Jason.decode(v) do
      {:ok, l} when is_list(l) -> l
      _ -> nil
    end
  end

  defp decode(_), do: nil

  defp bad?(nil, _), do: nil
  defp bad?(_label, nil), do: nil
  defp bad?(label, outcome), do: label in outcome.bad_labels

  @doc false
  def derive_faults(_key, _jobs, nil, _opts), do: []

  def derive_faults(key, jobs, outcome, opts) do
    by_id = Map.new(jobs, &{&1.job_id, &1})
    faulted_fn = Keyword.get(opts, :faulted_fn, &RoutineForm.faulted?(&1, @kind, &2))
    fallback_fn = Keyword.get(opts, :fallback_fn, &RoutineForm.fallback(&1, &2, &3, form: @kind))

    jobs
    |> Enum.filter(
      &(&1.arm == "held" and is_binary(&1.rerun_of) and bad?(&1.label, outcome) == false)
    )
    |> Enum.flat_map(fn held ->
      case by_id[held.rerun_of] do
        %{arm: "relaxed", label: label} = prior when is_binary(label) ->
          if bad?(label, outcome) == true and tier_ran?(prior) and
               not faulted_fn.(key, prior.job_id) do
            fallback_fn.(
              key,
              prior.job_id,
              "tier: old tier passed where the relaxed run failed (#{label})"
            )

            [prior.job_id]
          else
            []
          end

        _ ->
          []
      end
    end)
    |> Enum.uniq()
  end

  defp tier_ran?(job), do: job.planner_calls != [] and not job.infra_halted?

  defp audit_row(key, jobs, outcome, faults, p, since, now, opts) do
    counted = Enum.reject(jobs, & &1.probe?)

    arms =
      Map.new(["relaxed", "audit", "held"], fn arm ->
        js = Enum.filter(counted, &(&1.arm == arm))
        {arm, arm_stats(arm, js, outcome)}
      end)

    %{
      key: key,
      window_days: p.window_days,
      since: DateTime.to_iso8601(since),
      at: DateTime.to_iso8601(now),
      scope: "non_probe",
      probe_jobs_left_out: length(jobs) - length(counted),
      read_capped: length(jobs) >= p.read_limit,
      arms: arms,
      coverage: Keyword.get(opts, :coverage_fn, &RoutineForm.coverage(&1, @kind)).(key),
      faults_written: length(faults),
      decides:
        "nothing — a readout; at this volume an arm comparison catches a collapse, not a small loss"
    }
  end

  defp arm_stats(arm, js, outcome) do
    steps = js |> Enum.map(& &1.steps) |> Enum.filter(&is_integer/1)

    base = %{
      jobs: length(js),
      ended_ok: Enum.count(js, & &1.ok?),
      halted: Enum.count(js, & &1.halted?),
      infra_halted: Enum.count(js, & &1.infra_halted?),
      mean_planner_steps:
        if(steps == [], do: nil, else: Float.round(Enum.sum(steps) / length(steps), 2)),
      models:
        js
        |> Enum.flat_map(& &1.planner_calls)
        |> Enum.frequencies_by(&"#{&1["profile"] || "?"}/#{&1["model"] || "?"}")
    }

    base =
      if arm == "relaxed" do
        esc = js |> Enum.map(& &1.escalation) |> Enum.filter(&is_binary/1)

        Map.merge(base, %{
          escalated: length(esc),
          escalation_reasons: Enum.frequencies_by(esc, &RoutineForm.reason_class/1)
        })
      else
        base
      end

    if outcome do
      Map.merge(base, %{
        labels: js |> Enum.map(&(&1.label || "none")) |> Enum.frequencies(),
        bad: Enum.count(js, &(bad?(&1.label, outcome) == true))
      })
    else
      base
    end
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if Keyword.get(opts, :mode, mode()) == :off do
      %{disabled: "routine_tier_audit_mode off"}
    else
      run_tick(opts)
    end
  rescue
    e ->
      Logger.warning("[routine_tier] tick crashed: #{Exception.message(e)}")
      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason -> %{examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp run_tick(opts) do
    keys = Keyword.get(opts, :keys_fn, &all_tier_keys/0).()
    now = Keyword.get(opts, :now, DateTime.utc_now())

    if keys == [] do
      %{examined: 0, keys: 0}
    else
      with {:ok, events} <- Keyword.get(opts, :memo_fn, &read_memo/0).() do
        recent = audited_recently(events, now, RoutineProfile.params().resurface_days)

        results =
          Enum.map(keys, fn {k, _} = kf ->
            {k, audit(kf, Keyword.put(opts, :row, not MapSet.member?(recent, k)))}
          end)

        errors =
          for {k, {:error, r}} <- results, do: "#{k}: #{inspect(r) |> String.slice(0, 200)}"

        oks = for {_, {:ok, m}} <- results, do: m

        base = %{
          examined: Enum.sum(Enum.map(oks, & &1.jobs)),
          keys: length(keys),
          audited: Enum.count(oks, &(&1.row != nil)),
          faults_written: Enum.sum(Enum.map(oks, & &1.faults_written))
        }

        if errors == [],
          do: base,
          else: Map.merge(base, %{examined: 0, error: Enum.join(errors, "; ")})
      else
        {:error, reason} -> %{examined: 0, error: "memo read failed: #{inspect(reason)}"}
      end
    end
  end

  defp all_tier_keys, do: RoutineForm.all_in(@kind)

  defp read_memo do
    case Crane.EventLog.fetch(@n5, @memo_read) do
      {:ok, events, _} -> {:ok, events}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def audited_recently(events, now, days) do
    cutoff = DateTime.add(now, -days, :day)

    events
    |> Enum.filter(&(&1.type == @audit_row and after?(&1[:at], cutoff)))
    |> MapSet.new(fn %{payload: pl} -> pl["key"] || pl[:key] end)
  end

  defp after?(%DateTime{} = at, cutoff), do: DateTime.compare(at, cutoff) == :gt

  defp after?(%NaiveDateTime{} = at, cutoff),
    do: after?(DateTime.from_naive!(at, "Etc/UTC"), cutoff)

  defp after?(at, cutoff) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> after?(dt, cutoff)
      _ -> false
    end
  end

  defp after?(_, _), do: false

  @spec parse_entry(String.t()) :: {String.t(), String.t()}
  def parse_entry(entry) do
    case String.split(String.trim(entry), "=", parts: 2) do
      [key, to] -> {String.trim(key), String.trim(to)}
      [key] -> {key, "routine"}
    end
  end

  @spec apply_env(keyword()) :: [{String.t(), term()}]
  def apply_env(opts \\ []) do
    entries =
      Keyword.get_lazy(opts, :tier_keys, fn ->
        Application.get_env(:crane, :routine_tier_keys, [])
      end)

    wanted = Enum.map(entries, &parse_entry/1)
    listed = Enum.map(wanted, &elem(&1, 0))
    now = Keyword.get(opts, :now, DateTime.utc_now())
    row_fn = Keyword.get(opts, :row_fn, &profile_row/1)

    door =
      Map.new(
        Keyword.take(opts, [:append]) ++
          [now: now, origin: :outside_in, via: "operator:env", by: "operator"]
      )

    removed =
      for {key, %{via: "operator:env"}} <- RoutineForm.all_in(@kind), key not in listed do
        {key,
         RoutineForm.revert(
           key,
           Map.merge(door, %{form: @kind, reason: "removed from CRANE_ROUTINE_TIER_KEYS"})
         )}
      end

    added =
      for {key, to} <- wanted, RoutineForm.current(key, @kind).form != @kind do
        outcome =
          case row_fn.(key) do
            nil ->
              {:error, :no_profile_row}

            row ->
              guard = RoutineForm.normalize_guard(row["guard"] || row[:guard])

              if is_nil(guard) do
                {:error, :no_guard}
              else
                RoutineForm.embed_form(
                  key,
                  @kind,
                  env_spec(key, to, row),
                  Map.merge(door, %{
                    guard: guard,
                    evidence: %{source: "operator:env", profile_row: row["_row"] || row[:_row]}
                  })
                )
              end
          end

        case outcome do
          {:ok, form} ->
            {key, {:ok, form}}

          {:error, why} ->
            reason = RoutineForm.env_skipped(key, @kind, why, Keyword.take(opts, [:append]))

            Logger.warning(
              "[routine_tier] #{key} listed in CRANE_ROUTINE_TIER_KEYS not embedded: #{reason}"
            )

            {key, {:skipped, reason}}
        end
      end

    removed ++ added
  rescue
    e ->
      Crane.FailSoft.record("routine_tier.apply_env", e)
      []
  end

  @doc false
  def env_spec(key, to, row) do
    sig = row["signature"] || row[:signature] || ""
    outcomes = Application.get_env(:crane, :routine_tier_outcomes, %{})

    %{
      from: "as_launched",
      to: to,
      audit_share: params().audit_share,
      tools: sig |> RoutineShapes.tools_of() |> Enum.uniq(),
      step_limit: nil,
      outcome: Map.get(outcomes, RoutineForm.caller_of(key))
    }
  end

  @doc false
  def profile_row(key) do
    case RoutineProfile.newest_event(key) do
      nil -> nil
      e -> Map.put(e.payload, "_row", %{"id" => e[:id], "at" => iso(e[:at])})
    end
  end

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(%NaiveDateTime{} = at), do: NaiveDateTime.to_iso8601(at) <> "Z"
  defp iso(at), do: at

  defp field(payload, k) when is_map(payload),
    do: Map.get(payload, k) || Map.get(payload, Atom.to_string(k))

  defp field(_, _), do: nil

  defp safe_scope(job_id) do
    Crane.Context.Provenance.scope(job_id)
  rescue
    e ->
      Crane.FailSoft.record("routine_tier.scope", e)
      nil
  catch
    kind, reason ->
      Crane.FailSoft.record("routine_tier.scope", {kind, reason})
      nil
  end
end
