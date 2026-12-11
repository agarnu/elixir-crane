# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.RoutineProfile do
  @moduledoc """
  Profiles recurring tool-call routines in the improvement stream. It reads job events, groups
  jobs by caller and tool signature, and classifies each tool parameter as constant, copied
  from the job goal, or authored. From the constant and copied parameters it derives per-tool
  rules, predicts calls from a new goal, and scores those predictions against the calls jobs
  actually made. Each profiled routine is appended as an event with a prefetch, pipeline, or
  agentic recommendation, and routines profiled within the resurfacing window are skipped.
  Only observe mode runs a pass; otherwise tick returns a disabled marker.
  - tick/1 runs one profiling pass.
  - profile/3 builds classes, rules, guard, score, and recommendation for a job set.
  - predict/3 expands rules into predicted calls for a goal.
  - score/3 compares predicted calls with observed calls.
  - recommend/1 picks the label and its reasons.
  """

  require Logger

  alias Crane.Improvement.{RoutineForm, RoutineShapes}

  @stream "improvement:n5"
  @guard_min 16
  @guard_max 120
  @max_other_jobs 500
  @profiled "routine_profiled"
  @memo_read 500

  @families [
    {"job", ~r/\Ajob-\d+-[0-9a-f]{6}\z/, "job-1-0a0b0c"},
    {"task", ~r/\Atask-\d+\z/, "task-1"},
    {"notebook", ~r/\Anb-[0-9a-f]{8}\z/, "nb-0a0b0c0d"},
    {"principle", ~r/\Aprinciple-[0-9a-f]{16}\z/, "principle-0a0b0c0d0e0f0a0b"},
    {"trace", ~r/\Atrace-[a-z_:-]+-[0-9a-f]{6}\z/, "trace-item-0a0b0c"},
    {"initiative", ~r/\Ainitiative-\d+\z/, "initiative-1"}
  ]

  @defaults %{
    const_share: 0.9,
    copied_share: 0.8,
    min_copied_chars: 6,
    optional_below: 0.5,
    max_predicted: 8,
    goal_chars: 20_000,
    max_jobs_per_routine: 50,
    max_profiled_per_tick: 5,
    resurface_days: 7
  }

  @spec mode() :: :observe | :off
  def mode do
    case Application.get_env(:crane, :routine_profile_mode, :off) do
      :observe -> :observe
      "observe" -> :observe
      _ -> :off
    end
  end

  @spec params() :: map()
  def params, do: Map.merge(@defaults, Map.new(Application.get_env(:crane, :routine_profile, [])))

  def families, do: @families

  @spec id_family(term()) :: String.t() | nil
  def id_family(value) when is_binary(value) do
    Enum.find_value(@families, fn {name, re, _} -> if Regex.match?(re, value), do: name end)
  end

  def id_family(_), do: nil

  def jobs_sql do
    """
    WITH ev AS (
      SELECT s.stream_uuid st, e.event_type t, e.data d, e.created_at at, se.stream_version v
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE s.stream_uuid = ANY($1::text[])
        AND e.event_type IN ('job_asked', 'tool_call', 'tool_result', 'routine_prefetch_called', 'routine_prefetch_ran')
    )
    SELECT substr(st, 5) job_id,
      (array_agg(at ORDER BY v) FILTER (WHERE t = 'job_asked'))[1] asked_at,
      (array_agg(left(d->>'goal', $2::int) ORDER BY v) FILTER (WHERE t = 'job_asked'))[1] goal,
      (array_agg(length(d->>'goal') ORDER BY v) FILTER (WHERE t = 'job_asked'))[1] goal_chars,
      coalesce(jsonb_agg(jsonb_build_object('t', t, 'tool', d->>'tool', 'params', d->'params') ORDER BY v)
        FILTER (WHERE t IN ('tool_call', 'tool_result', 'routine_prefetch_called')), '[]'::jsonb) events,
      coalesce(bool_or(t = 'routine_prefetch_ran'), false) prefetch_ran
    FROM ev GROUP BY st
    """
  end

  @columns ~w(job_id asked_at goal goal_chars events prefetch_ran)

  @spec read_jobs([String.t()], pos_integer()) :: {:ok, [map()]} | {:error, term()}
  def read_jobs([], _goal_chars), do: {:ok, []}

  def read_jobs(job_ids, goal_chars) do
    streams = Enum.map(job_ids, &("job:" <> &1))

    case Crane.Repo.query(jobs_sql(), [streams, goal_chars], timeout: 60_000) do
      {:ok, %{rows: rows}} -> {:ok, Enum.map(rows, &(@columns |> Enum.zip(&1) |> Map.new()))}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec jobs_from_raw([map()], keyword()) :: [map()]
  def jobs_from_raw(raw, opts \\ []) when is_list(raw) do
    cut = Keyword.get(opts, :goal_chars, params().goal_chars)
    Enum.map(raw, &job_from_raw(&1, cut))
  end

  defp job_from_raw(r, cut) do
    events = decode(r["events"]) || []

    entries =
      Enum.flat_map(events, fn
        %{"t" => "tool_call", "tool" => t} = e when is_binary(t) ->
          [{:call, t, clean_params(e["params"])}]

        %{"t" => "tool_result", "tool" => t} when is_binary(t) ->
          [{:result, t, nil}]

        _ ->
          []
      end)

    flags = RoutineShapes.nested_flags(Enum.map(entries, fn {k, t, _} -> {k, t} end))
    calls = for({:call, t, p} <- entries, do: {t, p}) |> Enum.zip(flags)

    prefetched =
      for %{"t" => "routine_prefetch_called", "tool" => t} = e <- events,
          is_binary(t),
          do: {t, clean_params(e["params"])}

    {calls, _left} =
      Enum.map_reduce(calls, prefetched, fn {{t, p}, nested?}, left ->
        if not nested? and {t, p} in left do
          {%{tool: t, params: p, nested: false, prefetched: true}, List.delete(left, {t, p})}
        else
          {%{tool: t, params: p, nested: nested?, prefetched: false}, left}
        end
      end)

    goal = r["goal"] || ""
    whole = r["goal_chars"] || String.length(goal)

    %{
      job_id: r["job_id"],
      day: day_of(r["asked_at"]),
      goal: goal,
      goal_clipped: is_integer(whole) and whole > cut,
      prefetch_ran: r["prefetch_ran"] == true,
      calls: calls
    }
  end

  defp decode(v) when is_list(v), do: v

  defp decode(v) when is_binary(v) do
    case Jason.decode(v) do
      {:ok, l} when is_list(l) -> l
      _ -> nil
    end
  end

  defp decode(_), do: nil

  defp clean_params(p) when is_map(p) do
    p
    |> Enum.reject(fn {k, _} -> String.starts_with?(to_string(k), "__") end)
    |> Map.new(fn {k, v} -> {to_string(k), v} end)
  end

  defp clean_params(_), do: %{}

  def model_calls(job), do: Enum.filter(job.calls, &(not &1.nested and not &1.prefetched))

  @spec classify([map()], map()) :: [map()]
  def classify(jobs, p \\ params()) do
    jobs
    |> Enum.flat_map(fn job ->
      job |> model_calls() |> Enum.map(&{&1.tool, &1.params, job.goal})
    end)
    |> Enum.group_by(&elem(&1, 0))
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {tool, calls} ->
      n = length(calls)

      calls
      |> Enum.flat_map(fn {_, params, _} -> Map.keys(params) end)
      |> Enum.reject(&String.starts_with?(to_string(&1), "__"))
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.map(fn param ->
        present =
          for {_, params, goal} <- calls, Map.has_key?(params, param), do: {params[param], goal}

        param_class(tool, param, n, present, p)
      end)
    end)
  end

  defp param_class(tool, param, n, present, p) do
    k = length(present)
    base = %{tool: tool, param: param, calls: n, present: k, optional: k / n < p.optional_below}
    {top, top_count} = present |> Enum.frequencies_by(&elem(&1, 0)) |> Enum.max_by(&elem(&1, 1))

    copied =
      present
      |> Enum.flat_map(fn {v, goal} ->
        with true <- is_binary(v) and String.length(v) >= p.min_copied_chars,
             fam when is_binary(fam) <- id_family(v),
             true <- String.contains?(goal || "", v) do
          [fam]
        else
          _ -> []
        end
      end)
      |> Enum.frequencies()

    {fam, fam_count} = Enum.max_by(copied, &elem(&1, 1), fn -> {nil, 0} end)

    cond do
      top_count / k >= p.const_share -> Map.merge(base, %{class: "const", value: top})
      fam_count / k >= p.copied_share -> Map.merge(base, %{class: "copied", family: fam})
      true -> Map.put(base, :class, "authored")
    end
  end

  @spec rules([map()], keyword()) :: [map()]
  def rules(classes, opts \\ []) do
    classes
    |> Enum.group_by(& &1.tool)
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {tool, cs} ->
      required = Enum.reject(cs, & &1.optional)
      optional = Enum.filter(cs, & &1.optional)
      copied = Enum.filter(required, &(&1.class == "copied"))

      if Enum.all?(optional, &(&1.class == "const")) and
           Enum.all?(required, &(&1.class in ["const", "copied"])) and
           length(copied) <= 1 do
        bind = with [c] <- copied, do: %{param: c.param, family: c.family}, else: (_ -> nil)

        rule = %{
          tool: tool,
          const_params:
            required |> Enum.filter(&(&1.class == "const")) |> Map.new(&{&1.param, &1.value}),
          bind: bind
        }

        [Map.put(rule, :read_only, read_only?(rule, opts))]
      else
        []
      end
    end)
  end

  @spec read_only?(map(), keyword()) :: boolean()
  def read_only?(rule, opts \\ []) do
    rule = normalize_rule(rule)
    manifest_fn = Keyword.get(opts, :manifest_fn, &Crane.Permissions.manifest_for/1)

    with %{tool: tool} when is_binary(tool) <- rule,
         {:ok, m} <- manifest_fn.(tool) do
      Crane.Tool.Manifest.read_only?(m, sample_params(rule))
    else
      _ -> false
    end
  rescue
    e ->
      Crane.FailSoft.record("routine_profile.read_only", e)
      false
  end

  defp sample_params(%{const_params: c, bind: %{param: p, family: f}}) do
    example = Enum.find_value(@families, "", fn {name, _, ex} -> if name == f, do: ex end)
    Map.put(c, p, example)
  end

  defp sample_params(%{const_params: c}), do: c

  @spec normalize_rule(term()) :: map() | nil
  def normalize_rule(%{tool: t} = r) when is_binary(t),
    do: %{
      tool: t,
      const_params: r[:const_params] || %{},
      bind: normalize_bind(r[:bind]),
      read_only: r[:read_only] == true
    }

  def normalize_rule(%{"tool" => t} = r) when is_binary(t),
    do: %{
      tool: t,
      const_params: r["const_params"] || %{},
      bind: normalize_bind(r["bind"]),
      read_only: r["read_only"] == true
    }

  def normalize_rule(_), do: nil

  defp normalize_bind(%{param: p, family: f}), do: %{param: to_string(p), family: to_string(f)}
  defp normalize_bind(%{"param" => p, "family" => f}), do: %{param: p, family: f}
  defp normalize_bind(_), do: nil

  @spec predict([map()], String.t() | nil, keyword()) :: %{calls: [map()], capped: boolean()}
  def predict(rules, goal, opts \\ []) do
    max = Keyword.get(opts, :max, params().max_predicted)

    all =
      rules
      |> Enum.map(&normalize_rule/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.flat_map(fn
        %{bind: nil} = r ->
          [%{tool: r.tool, params: r.const_params}]

        %{bind: %{param: p, family: f}} = r ->
          for id <- ids_in(goal || "", f),
              do: %{tool: r.tool, params: Map.put(r.const_params, p, id)}
      end)

    %{calls: Enum.take(all, max), capped: length(all) > max}
  end

  @spec ids_in(String.t(), String.t()) :: [String.t()]
  def ids_in(text, family) when is_binary(text) do
    case Enum.find(@families, &(elem(&1, 0) == family)) do
      {_, re, _} ->
        inner = re.source |> String.trim_leading("\\A") |> String.trim_trailing("\\z")
        scan = Regex.compile!("(?<![A-Za-z0-9_-])" <> inner <> "(?![A-Za-z0-9_-])")
        scan |> Regex.scan(text) |> Enum.map(&hd/1) |> Enum.uniq()

      nil ->
        []
    end
  end

  @spec score([map()], [map()], keyword()) :: [map()]
  def score(rules, jobs, opts \\ []) do
    {pre, plain} = Enum.split_with(jobs, & &1.prefetch_ran)

    rules
    |> Enum.map(&normalize_rule/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn rule ->
      per_job = Enum.map(plain, &job_score(rule, &1, opts))
      sum = fn k -> per_job |> Enum.map(&Map.fetch!(&1, k)) |> Enum.sum() end
      {predicted, called, hit} = {sum.(:predicted), sum.(:called), sum.(:hit)}

      days =
        per_job
        |> Enum.group_by(& &1.day)
        |> Enum.count(fn {day, js} -> not is_nil(day) and Enum.all?(js, & &1.covered) end)

      %{
        tool: rule.tool,
        bind: rule.bind,
        predicted: predicted,
        called: called,
        hit: hit,
        recall: ratio(hit, called),
        precision: ratio(hit, predicted),
        jobs: length(plain),
        jobs_fully_covered: Enum.count(per_job, & &1.covered),
        days_fully_covered: days,
        steps_saved_upper: hit,
        with_prefetch: with_prefetch(rule, pre, opts)
      }
    end)
  end

  defp job_score(rule, job, opts) do
    predicted = rule_calls(rule, job.goal, opts)

    called =
      job
      |> model_calls()
      |> Enum.filter(&(&1.tool == rule.tool))
      |> Enum.map(&project(rule, &1.params))
      |> Enum.uniq()

    hit = Enum.count(called, &(&1 in predicted))

    %{
      day: job.day,
      predicted: length(predicted),
      called: length(called),
      hit: hit,
      covered: Enum.all?(called, &(&1 in predicted))
    }
  end

  defp with_prefetch(rule, jobs, opts) do
    per =
      Enum.map(jobs, fn job ->
        predicted = rule_calls(rule, job.goal, opts)
        mine = Enum.filter(job.calls, &(&1.tool == rule.tool and not &1.nested))
        made = mine |> Enum.filter(& &1.prefetched) |> Enum.map(&project(rule, &1.params))
        model = mine |> Enum.reject(& &1.prefetched) |> Enum.map(&project(rule, &1.params))

        %{
          prefetched: length(made),
          re_called: Enum.count(model, &(&1 in made)),
          extra: Enum.count(model, &(&1 not in predicted))
        }
      end)

    %{
      jobs: length(jobs),
      prefetched: per |> Enum.map(& &1.prefetched) |> Enum.sum(),
      re_called: per |> Enum.map(& &1.re_called) |> Enum.sum(),
      extra: per |> Enum.map(& &1.extra) |> Enum.sum()
    }
  end

  defp rule_calls(rule, goal, opts) do
    %{calls: calls} = predict([rule], goal, max: Keyword.get(opts, :max, params().max_predicted))
    calls |> Enum.map(&project(rule, &1.params)) |> Enum.uniq()
  end

  defp project(rule, params) do
    keys = Map.keys(rule.const_params) ++ if(rule.bind, do: [rule.bind.param], else: [])
    Map.take(params || %{}, keys)
  end

  defp ratio(_, 0), do: nil
  defp ratio(a, b), do: Float.round(a / b, 3)

  @spec recommend(map()) :: %{label: String.t(), why: [String.t()]}
  def recommend(%{signature: sig, classes: classes, rules: rules, score: score}) do
    called = Map.new(score, &{&1.tool, &1.called})
    tools = RoutineShapes.tools_of(sig)
    predictable = MapSet.new(rules, & &1.tool)

    authored =
      classes
      |> Enum.filter(&(&1.class == "authored"))
      |> Enum.map(
        &"#{&1.tool}.#{&1.param} authored#{if &1.optional, do: " (optional)", else: ""}"
      )

    unpredictable = for t <- tools, not MapSet.member?(predictable, t), do: "#{t} unpredictable"

    cond do
      Enum.any?(rules, &(&1.read_only and Map.get(called, &1.tool, 0) >= 3)) ->
        %{label: "prefetch", why: authored ++ unpredictable}

      tools != [] and unpredictable == [] ->
        %{label: "pipeline", why: authored}

      true ->
        %{label: "agentic", why: authored ++ unpredictable}
    end
  end

  @spec profile([map()], String.t(), keyword()) :: map()
  def profile(jobs, sig, opts \\ []) do
    p = Keyword.get(opts, :params, params())
    classes = classify(jobs, p)
    rules = rules(classes, opts)
    score = score(rules, jobs, max: p.max_predicted)

    guard = guard(Enum.map(jobs, & &1.goal))
    rec = recommend(%{signature: sig, classes: classes, rules: rules, score: score})

    rec =
      if rec.label == "prefetch" and is_nil(guard),
        do: %{rec | why: rec.why ++ ["no guard: the goals share no #{@guard_min}-character head"]},
        else: rec

    %{
      jobs: length(jobs),
      goal_clipped: Enum.count(jobs, & &1.goal_clipped),
      params: classes,
      rules: rules,
      guard: guard,
      score: score,
      recommend: rec
    }
  end

  @spec guard([String.t() | nil]) :: %{goal_prefix: String.t()} | nil
  def guard(goals) do
    goals = Enum.map(goals, &(&1 || ""))

    case goals do
      [] ->
        nil

      [first | _] ->
        lcp = Enum.reduce(goals, first, &common_prefix/2)
        cut = String.slice(lcp, 0, @guard_max)

        whole? =
          Enum.all?(
            goals,
            &(String.length(&1) == String.length(cut) or
                boundary?(String.at(&1, String.length(cut))))
          )

        prefix = if whole?, do: String.trim_trailing(cut), else: trim_to_word(cut)

        if String.length(prefix) >= @guard_min, do: %{goal_prefix: prefix}, else: nil
    end
  end

  defp common_prefix(a, b) do
    a
    |> String.graphemes()
    |> Enum.zip(String.graphemes(b))
    |> Enum.take_while(fn {x, y} -> x == y end)
    |> Enum.map_join(&elem(&1, 0))
  end

  defp boundary?(c), do: c != nil and String.trim(c) == ""

  defp trim_to_word(s) do
    case Regex.run(~r/\A(.*\S)\s+\S*\z/su, s) do
      [_, head] -> head
      nil -> ""
    end
  end

  @spec guard_share(map() | nil, [String.t()]) :: float() | nil
  def guard_share(nil, _), do: nil
  def guard_share(_, []), do: nil

  def guard_share(%{goal_prefix: p}, heads),
    do: Float.round(Enum.count(heads, &String.starts_with?(&1 || "", p)) / length(heads), 3)

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if Keyword.get(opts, :mode, mode()) == :off do
      %{disabled: "routine_profile_mode off"}
    else
      run(opts)
    end
  rescue
    e ->
      Logger.warning("[routine_profile] tick crashed: #{Exception.message(e)}")
      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[routine_profile] tick exited: #{inspect(reason)}")
      %{examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp run(opts) do
    p = Keyword.get(opts, :params, params())
    sp = Keyword.get(opts, :shape_params, RoutineShapes.params())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = DateTime.add(now, -sp.window_days, :day)
    window_fn = Keyword.get(opts, :window_fn, &RoutineShapes.read_window/2)
    jobs_fn = Keyword.get(opts, :jobs_fn, &read_jobs/2)

    with {:window, {:ok, %{rows: rows} = window}} <- {:window, window_fn.(since, sp.read_limit)},
         {:memo, {:ok, memo_events}} <- {:memo, Keyword.get(opts, :memo_fn, &read_memo/0).()} do
      append = Keyword.get(opts, :append, &Crane.EventLog.append/3)
      form_fn = Keyword.get(opts, :form_fn, &RoutineForm.current/1)
      memo = memo(memo_events, now, p.resurface_days)

      members = members(rows)

      routines = rows |> RoutineShapes.shapes() |> Enum.filter(&RoutineShapes.routine?(&1, sp))

      due =
        routines
        |> Enum.map(&{RoutineShapes.key(&1.caller, &1.signature), &1})
        |> Enum.reject(fn {k, _} -> MapSet.member?(memo, k) end)
        |> Enum.take(p.max_profiled_per_tick)

      ids =
        due
        |> Enum.flat_map(fn {k, _} ->
          members |> Map.get(k, []) |> Enum.take(p.max_jobs_per_routine)
        end)

      case jobs_fn.(ids, p.goal_chars) do
        {:ok, raw} ->
          by_id = raw |> jobs_from_raw(goal_chars: p.goal_chars) |> Map.new(&{&1.job_id, &1})
          others = Map.new(due, fn {k, shape} -> {k, others(rows, shape.caller, k)} end)

          heads =
            Keyword.get(opts, :heads_fn, &read_heads/1).(
              others
              |> Map.values()
              |> List.flatten()
              |> Enum.uniq()
            )

          Enum.each(due, fn {k, shape} ->
            jobs =
              members
              |> Map.get(k, [])
              |> Enum.take(p.max_jobs_per_routine)
              |> Enum.map(&by_id[&1])
              |> Enum.reject(&is_nil/1)

            prof = profile(jobs, shape.signature, Keyword.put(opts, :params, p))

            share =
              case heads do
                {:ok, h} ->
                  %{
                    guard_other_share:
                      guard_share(
                        prof.guard,
                        others[k] |> Enum.map(&h[&1]) |> Enum.reject(&is_nil/1)
                      ),
                    guard_other_jobs: length(others[k])
                  }

                {:error, reason} ->
                  %{
                    guard_other_share: nil,
                    guard_other_jobs: length(others[k]),
                    guard_other_error: inspect(reason)
                  }
              end

            append.(
              @stream,
              @profiled,
              prof
              |> Map.merge(share)
              |> Map.merge(%{
                key: k,
                caller: shape.caller,
                signature: shape.signature,
                form: form_fn.(k)
              })
            )
          end)

          if due != [],
            do:
              Logger.info(
                "[routine_profile] #{length(due)} routine(s) profiled over #{length(raw)} jobs"
              )

          %{
            examined: length(rows),
            routines: length(routines),
            profiled: length(due),
            jobs_read: length(raw),
            window_short: Map.get(window, :capped, false) == true
          }

        {:error, reason} ->
          Logger.warning("[routine_profile] jobs read failed: #{inspect(reason)}")
          %{examined: 0, error: "jobs read failed: #{inspect(reason)}"}
      end
    else
      {:window, {:error, reason}} ->
        %{examined: 0, error: "window read failed: #{inspect(reason)}"}

      {:memo, {:error, reason}} ->
        %{examined: 0, error: "memo read failed: #{inspect(reason)}"}

      {step, other} ->
        %{examined: 0, error: "#{step} read returned #{inspect(other) |> String.slice(0, 200)}"}
    end
  end

  defp others(rows, caller, key) do
    rows
    |> Enum.filter(&(&1.caller == caller and not &1.probe? and &1.tools != []))
    |> Enum.reject(&(RoutineShapes.key(&1.caller, RoutineShapes.signature(&1.tools)) == key))
    |> Enum.map(& &1.job_id)
    |> Enum.take(@max_other_jobs)
  end

  @spec read_heads([String.t()]) :: {:ok, map()} | {:error, term()}
  def read_heads([]), do: {:ok, %{}}

  def read_heads(job_ids) do
    sql = """
    SELECT substr(s.stream_uuid, 5), left(e.data->>'goal', $2::int)
    FROM eventstore.events e
    JOIN eventstore.stream_events se ON se.event_id = e.event_id
    JOIN eventstore.streams s ON s.stream_id = se.stream_id
    WHERE s.stream_uuid = ANY($1::text[]) AND e.event_type = 'job_asked'
    """

    case Crane.Repo.query(sql, [Enum.map(job_ids, &("job:" <> &1)), @guard_max], timeout: 60_000) do
      {:ok, %{rows: rows}} -> {:ok, Map.new(rows, fn [id, head] -> {id, head} end)}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec members([map()]) :: %{String.t() => [String.t()]}
  def members(rows) do
    rows
    |> Enum.filter(&(&1.ok? and not &1.probe? and &1.tools != [] and is_binary(&1.caller)))
    |> Enum.group_by(
      &RoutineShapes.key(&1.caller, RoutineShapes.signature(&1.tools)),
      & &1.job_id
    )
  end

  @doc false
  def memo(events, now, resurface_days) do
    cutoff = DateTime.add(now, -resurface_days, :day)

    events
    |> Enum.filter(&(&1.type == @profiled and recent?(&1.at, cutoff)))
    |> MapSet.new(fn %{payload: pl} -> pl["key"] || pl[:key] end)
  end

  defp recent?(%DateTime{} = at, cutoff), do: DateTime.compare(at, cutoff) == :gt

  defp recent?(at, cutoff) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> recent?(dt, cutoff)
      _ -> false
    end
  end

  defp recent?(_, _), do: false

  defp read_memo do
    case Crane.EventLog.fetch(@stream, @memo_read) do
      {:ok, events, _} -> {:ok, events}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec newest_row(String.t(), keyword()) :: map() | nil
  def newest_row(key, opts \\ []) do
    case newest_event(key, opts) do
      nil -> nil
      e -> e.payload
    end
  end

  @spec newest_event(String.t(), keyword()) :: map() | nil
  def newest_event(key, opts \\ []) do
    fetch = Keyword.get(opts, :fetch_fn, fn -> Crane.EventLog.fetch(@stream, @memo_read) end)

    case fetch.() do
      {:ok, events, _} ->
        events
        |> Enum.filter(&(&1.type == @profiled and (&1.payload["key"] || &1.payload[:key]) == key))
        |> Enum.max_by(&(&1[:id] || 0), fn -> nil end)

      _ ->
        nil
    end
  end

  defp day_of(%DateTime{} = at), do: DateTime.to_date(at)
  defp day_of(%NaiveDateTime{} = at), do: NaiveDateTime.to_date(at)

  defp day_of(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} ->
        DateTime.to_date(dt)

      _ ->
        with {:ok, n} <- NaiveDateTime.from_iso8601(at),
             do: NaiveDateTime.to_date(n),
             else: (_ -> nil)
    end
  end

  defp day_of(_), do: nil
end
