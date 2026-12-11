# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Delegate do
  @moduledoc """
  Tool implementation that lets an actor delegate a sub-task to another actor, which runs its
  own reasoning loop and returns a result. It validates delegate call arguments and dispatches
  them: single delegation, batch start of several concurrent sub-tasks, asynchronous start
  with later collection through join_job_ids, and resumption of a parked sub-job. Sub-jobs
  inherit the parent channel, so delegation cannot widen reach, and delegation to channel-type
  actors is refused.

  - execute/2 validates and dispatches each delegate call shape
  - describe/0 and manifest/0 publish the parameters and the async open and settle contract
  - async_enabled?/0 reads the :delegate_async_mode setting
  - fanout_depth_limit/0 reads the :delegate_fanout_depth setting, defaulting to 1
  - collect/2 waits for previously started sub-jobs and returns their results
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:delegation, :registry_read, :eventlog_append],
      note:
        "sub-jobs inherit the parent channel, so delegation cannot widen reach (see run_sub_job/7)",
      opens: {:async, handle: "async_job_id"},
      settles:
        {:async,
         handle: "join_job_ids",
         opened_as: "async_job_id",
         terminal: {"status", ~w(complete partial blocked failed lost)},
         each: "results",
         each_handle: "sub_job_id"}
    )
  end

  alias Crane.{ExpertiseDirectoryServer, JobQueue, EventLog, ContextBuffer, Needs}
  alias Crane.Orchestrator.CapabilityRouting
  require Logger
  @sub_job_timeout_ms 3_600_000
  @min_sub_steps 3
  @max_sub_steps 30
  @max_async_children 8
  @collect_poll_ms 2_000

  @impl true
  def describe do
    %{
      name: "delegate",
      capabilities: ["delegation", "task-decomposition", "sub-task-routing", "coordination"],
      description:
        "Delegate a sub-task to a specialist actor who runs their own reasoning loop. " <>
          "Use when a task requires expertise you don't have, or when decomposing a complex problem. " <>
          "Delegation to channel-type actors (soul type \"channel\", e.g. engineer) is refused — " <>
          "channels are message endpoints, not workers. " <>
          "To run several independent sub-tasks in parallel, start them ALL in ONE call: pass tasks, a list of " <>
          "{goal, work_tags, capability|actor_id} objects (one per piece; no goal/join_job_ids alongside) — every " <>
          "piece starts at once and the result lists their sub_job_ids; then collect all of them with ONE call that " <>
          "passes join_job_ids. (Starting them one per call with wait false still works.) Give each parallel " <>
          "sub-task its own distinct goal and, where you can, its own capability or actor_id — never the same goal twice.",
      params: [
        %{
          name: "tasks",
          type: "array",
          required: false,
          description:
            "BATCH START: a list of 1–#{@max_async_children} sub-tasks to start concurrently in this one call, " <>
              "each an object {goal (required), work_tags, capability, actor_id, max_steps}. Returns one sub_job_id per task; " <>
              "collect them later with join_job_ids. Not combined with goal or join_job_ids. Each task is a distinct piece " <>
              "of work — two tasks with the same goal or the same work_tags are refused as one batch",
          default: nil
        },
        %{
          name: "goal",
          type: "string",
          required: true,
          description: "the sub-task goal for the delegate to accomplish",
          default: nil
        },
        %{
          name: "capability",
          type: "string",
          required: false,
          description:
            "desired capability to route to (e.g. 'document-embedding', 'code-review')",
          default: nil
        },
        %{
          name: "actor_id",
          type: "string",
          required: false,
          description: "specific actor ID to delegate to (bypasses routing)",
          default: nil
        },
        %{
          name: "max_steps",
          type: "integer",
          required: false,
          description: "step budget for the sub-job (default: auto)",
          default: nil
        },
        %{
          name: "resume_job_id",
          type: "string",
          required: false,
          description:
            "id of YOUR parked sub-job; 'goal' is then your answer to its question and the SAME job continues in place",
          default: nil
        },
        %{
          name: "operator_store_access",
          type: "boolean",
          required: false,
          description:
            "operator jobs only: pass true to let the sub-job use YOUR operator standing — blanket data-store access and adopting any staged soul update (logged). Default false — a sub-job gets none",
          default: false
        },
        %{
          name: "wait",
          type: "boolean",
          required: false,
          description:
            "default true (the call returns the finished result). false = start the sub-job and return at once with its sub_job_id; it runs concurrently with you and its result reaches you ONLY through a later call with join_job_ids. Use false for each of several independent sub-tasks you want running at the same time",
          default: true
        },
        %{
          name: "join_job_ids",
          type: "array",
          required: false,
          description:
            "ids of YOUR concurrent sub-jobs (started with wait false) to collect in one call; waits until every one has finished (or one asks you a question) and returns each result. Never combined with 'goal' in the same call: start work first (wait false), then join",
          default: nil
        },
        %{
          name: "work_tags",
          type: "array",
          required: false,
          description:
            "optional tags that classify THIS sub-task (e.g. [\"family:parsing\", \"source:community\", \"stat:mean\"]). Two sub-tasks under the same request are treated as the same work only when their tags (and the handles in their goals) match exactly — so tag each parallel sub-task with what makes it different",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => _, "join_job_ids" => ids, "goal" => goal})
      when is_binary(goal) and ((is_list(ids) and ids != []) or (is_binary(ids) and ids != "")) do
    if String.trim(goal) == "" do
      {:error, :schema, "goal cannot be empty"}
    else
      {:error, :schema,
       "ambiguous call: 'goal' (#{String.slice(String.trim(goal), 0, 80)}…) and 'join_job_ids' (#{inspect(ids)}) in one delegate " <>
         "call — nothing was started and nothing was collected. These are two different operations: first start the goal " <>
         "with wait false (one call), then collect every sub-job you want with join_job_ids (another call), or join first " <>
         "and start the goal after."}
    end
  end

  def execute(%{"__job_id__" => _, "tasks" => tasks} = params) when is_list(tasks) do
    cond do
      is_binary(Map.get(params, "goal")) and String.trim(Map.get(params, "goal")) != "" ->
        {:error, :schema,
         "ambiguous call: 'tasks' (#{length(tasks)}) and 'goal' in one delegate call — nothing was started. " <>
           "Put every piece in 'tasks' (one object per piece) and drop 'goal', or start the goal alone."}

      Map.get(params, "join_job_ids") not in [nil, [], ""] ->
        {:error, :schema,
         "ambiguous call: 'tasks' and 'join_job_ids' in one delegate call — nothing was started and nothing was " <>
           "collected. Start with tasks (one call), then collect with join_job_ids (another call)."}

      true ->
        start_batch(params, tasks)
    end
  end

  def execute(%{"__job_id__" => _, "tasks" => tasks}) when not is_nil(tasks),
    do:
      {:error, :schema,
       "'tasks' must be a list of objects, each {goal, work_tags, capability|actor_id}; got #{inspect(tasks) |> String.slice(0, 80)}"}

  def execute(%{"__job_id__" => parent_job_id, "join_job_ids" => ids})
      when is_list(ids) and ids != [] do
    collect(parent_job_id, ids)
  end

  def execute(%{"__job_id__" => parent_job_id, "join_job_ids" => ids})
      when is_binary(ids) and ids != "" do
    collect(parent_job_id, String.split(ids, ~r/[\s,]+/, trim: true))
  end

  def execute(%{"__job_id__" => parent_job_id, "goal" => goal} = params) when is_binary(goal) do
    cond do
      String.trim(goal) == "" ->
        {:error, :schema, "goal cannot be empty"}

      is_binary(Map.get(params, "resume_job_id")) and Map.get(params, "resume_job_id") != "" ->
        resume_parked(parent_job_id, Map.get(params, "resume_job_id"), goal)

      true ->
        capability = Map.get(params, "capability")
        actor_id = Map.get(params, "actor_id")
        from_actor = ContextBuffer.get_job_meta(parent_job_id)[:actor_id]
        {delegate_actor, route_info} = resolve_actor(capability, actor_id, from_actor)

        with :ok <-
               refusal_check(
                 :channel_actor,
                 refuse_channel_target(delegate_actor, capability),
                 parent_job_id,
                 delegate_actor,
                 route_info,
                 goal,
                 params
               ),
             :ok <-
               refusal_check(
                 :unroutable_actor,
                 refuse_unroutable_target(delegate_actor, route_info),
                 parent_job_id,
                 delegate_actor,
                 route_info,
                 goal,
                 params
               ),
             :ok <-
               refusal_check(
                 :degenerate_goal,
                 refuse_degenerate_goal(parent_job_id, goal),
                 parent_job_id,
                 delegate_actor,
                 route_info,
                 goal,
                 params
               ),
             :ok <-
               refusal_check(
                 :monitor_goal,
                 refuse_monitor_goal(parent_job_id, goal),
                 parent_job_id,
                 delegate_actor,
                 route_info,
                 goal,
                 params
               ),
             need =
               need_for(
                 parent_job_id,
                 work_key(route_info, delegate_actor),
                 route_info,
                 delegate_actor,
                 goal,
                 from_actor,
                 params
               ),
             :ok <-
               refusal_check(
                 :unstaffed_capability,
                 refuse_unstaffed_capability(need),
                 parent_job_id,
                 delegate_actor,
                 route_info,
                 goal,
                 params
               ) do
          {delegate_actor, route_info} =
            reroute_if_admitted(need, route_info, delegate_actor, from_actor)

          do_delegate(parent_job_id, delegate_actor, route_info, goal, params, from_actor, need)
        end
    end
  end

  def execute(%{"goal" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_),
    do: {:error, :schema, "missing required param 'goal' (string)"}

  @task_keys ~w(goal work_tags capability actor_id max_steps)

  defp start_batch(%{"__job_id__" => parent_job_id} = params, tasks) do
    n = length(tasks)

    uncollected =
      parent_job_id |> async_delegations() |> Enum.count(fn {_id, rec} -> not rec[:collected] end)

    depth = fanout_depth(parent_job_id)

    with :ok <- batch_enabled(),
         :ok <- batch_depth(depth),
         :ok <- batch_size(n, uncollected),
         {:ok, shaped} <- batch_shape(tasks),
         :ok <- batch_distinct(shaped) do
      outcomes =
        shaped
        |> Enum.with_index(1)
        |> Enum.map(fn {task, i} ->
          call =
            task
            |> Map.take(@task_keys)
            |> Map.merge(%{"__job_id__" => parent_job_id, "wait" => false})
            |> maybe_put("causation_id", Map.get(params, "causation_id"))

          case execute(call) do
            {:ok, %{sub_job_id: id} = res} ->
              {:started,
               %{
                 index: i,
                 sub_job_id: id,
                 goal: String.slice(task["goal"], 0, 120),
                 delegate_actor: res[:delegate_actor],
                 route: res[:route] || :started
               }
               |> maybe_put(:note, res[:note])}

            {:error, _class, msg} ->
              {:refused,
               %{index: i, goal: String.slice(task["goal"], 0, 120), error: to_string(msg)}}

            other ->
              {:refused,
               %{
                 index: i,
                 goal: String.slice(task["goal"], 0, 120),
                 error: "unexpected: #{inspect(other) |> String.slice(0, 120)}"
               }}
          end
        end)

      started = for {:started, m} <- outcomes, do: m
      refused = for {:refused, m} <- outcomes, do: m
      ids = Enum.map(started, & &1.sub_job_id)

      if ids != [],
        do: Crane.CascadeLedger.declare_expectation(cascade_root_for(parent_job_id), length(ids))

      concurrency = Crane.Tool.Concurrency.batch_advice(shaped)

      EventLog.append(
        "job:#{parent_job_id}",
        "delegation_batch_started",
        %{
          requested: n,
          started: length(started),
          refused: length(refused),
          sub_jobs: ids,
          refused_indexes: Enum.map(refused, & &1.index),
          fanout_depth: depth,
          uncollected_before: uncollected,
          concurrency: concurrency
        },
        correlation_id: correlation_id_for(parent_job_id)
      )

      if ids == [] do
        {:error, :execution,
         "none of the #{n} tasks could be started: " <>
           Enum.map_join(refused, "; ", &"##{&1.index} (#{&1.goal}) — #{&1.error}")}
      else
        {:ok,
         %{
           batch: true,
           async: true,
           completed: false,
           status: "running",
           sub_job_ids: ids,
           async_job_id: ids,
           started: started,
           refused: refused,
           concurrency: concurrency,
           result:
             batch_result_text(n, started, refused) <>
               Crane.Tool.Concurrency.advice_text(concurrency)
         }}
      end
    end
  end

  defp batch_enabled do
    if async_enabled?(),
      do: :ok,
      else:
        {:error, :schema,
         "concurrent delegation is off (delegate_async_mode); delegate each piece with wait true, one at a time"}
  end

  defp batch_depth(depth) do
    if depth >= fanout_depth_limit() do
      {:error, :schema,
       "you are one of the concurrent sub-jobs your requester started (fan-out depth #{depth}), and a concurrent " <>
         "sub-job does not fan out again — the requester owns the width of this work. Do the pieces yourself, one " <>
         "at a time (wait true), or end with status \"partial\" naming the pieces so your requester can start them."}
    else
      :ok
    end
  end

  defp batch_size(n, uncollected) do
    cond do
      n == 0 ->
        {:error, :schema,
         "'tasks' is empty — list one object per piece of work, each with its own goal"}

      n > @max_async_children ->
        {:error, :schema,
         "#{n} tasks in one batch exceeds the #{@max_async_children} concurrent sub-jobs one job may hold — nothing was " <>
           "started. Start at most #{@max_async_children}, collect them, then start the rest"}

      uncollected + n > @max_async_children ->
        {:error, :schema,
         "this job already holds #{uncollected} concurrent sub-jobs it has not collected and #{n} more would exceed " <>
           "#{@max_async_children} — nothing was started. Collect them first (join_job_ids), or start fewer"}

      true ->
        :ok
    end
  end

  defp batch_shape(tasks) do
    shaped =
      tasks
      |> Enum.with_index(1)
      |> Enum.map(fn
        {%{} = t, i} ->
          t = Map.new(t, fn {k, v} -> {to_string(k), v} end)
          goal = Map.get(t, "goal")

          cond do
            not is_binary(goal) or String.trim(goal) == "" ->
              {:bad, i, "no goal"}

            Map.get(t, "wait") in [true, "true"] ->
              {:bad, i, "wait true — every task in a batch runs concurrently"}

            Map.has_key?(t, "join_job_ids") ->
              {:bad, i, "join_job_ids inside a task"}

            true ->
              {:ok, Map.put(t, "goal", String.trim(goal))}
          end

        {_, i} ->
          {:bad, i, "not an object"}
      end)

    case for {:bad, i, why} <- shaped, do: "##{i}: #{why}" do
      [] ->
        {:ok, for({:ok, t} <- shaped, do: t)}

      bad ->
        {:error, :schema,
         "malformed tasks — nothing was started: " <>
           Enum.join(bad, "; ") <>
           ". Each task is an object {goal (required), work_tags, capability|actor_id, max_steps}"}
    end
  end

  defp batch_distinct(shaped) do
    dup_goals =
      shaped
      |> Enum.with_index(1)
      |> Enum.group_by(fn {t, _} -> normalize_goal(t["goal"]) end, fn {_, i} -> i end)
      |> Enum.filter(fn {_, is} -> length(is) > 1 end)
      |> Enum.map(fn {_, is} -> is end)

    dup_tags =
      shaped
      |> Enum.with_index(1)
      |> Enum.map(fn {t, i} -> {tag_set(t["work_tags"]), i} end)
      |> Enum.reject(fn {tags, _} -> tags == nil end)
      |> Enum.group_by(fn {tags, _} -> tags end, fn {_, i} -> i end)
      |> Enum.filter(fn {_, is} -> length(is) > 1 end)
      |> Enum.map(fn {_, is} -> is end)

    case {dup_goals, dup_tags} do
      {[], []} ->
        :ok

      _ ->
        {:error, :schema,
         "tasks that are the same work — nothing was started: " <>
           Enum.map_join(dup_goals, "; ", &"same goal in tasks #{Enum.join(&1, ", ")}") <>
           if(dup_goals != [] and dup_tags != [], do: "; ", else: "") <>
           Enum.map_join(dup_tags, "; ", &"same work_tags in tasks #{Enum.join(&1, ", ")}") <>
           ". Give each task its own distinct goal and tags, or drop the duplicate"}
    end
  end

  defp batch_result_text(n, started, refused) do
    ids = Enum.map(started, & &1.sub_job_id)

    "started #{length(started)} of #{n} sub-jobs concurrently — " <>
      Enum.map_join(
        started,
        "; ",
        &"#{&1.sub_job_id} (#{&1.delegate_actor || "generic"}: #{&1.goal})"
      ) <>
      ". They are running now and NOT finished; nothing of them is known yet. Collect ALL of them with ONE delegate " <>
      "call: join_job_ids #{inspect(ids)}. Do not start them again, and do not report their work before the join " <>
      "returns it." <>
      if(refused == [],
        do: "",
        else:
          " NOT started (do these parts yourself or fix the call): " <>
            Enum.map_join(refused, "; ", &"##{&1.index} (#{&1.goal}) — #{&1.error}")
      )
  end

  defp maybe_put(map, _k, nil), do: map
  defp maybe_put(map, k, v), do: Map.put(map, k, v)

  defp normalize_goal(goal) when is_binary(goal),
    do: goal |> String.downcase() |> String.replace(~r/\s+/, " ") |> String.trim()

  defp normalize_goal(_), do: ""

  defp tag_set(tags) when is_list(tags) and tags != [],
    do:
      tags
      |> Enum.map(&(&1 |> to_string() |> String.downcase() |> String.trim()))
      |> Enum.reject(&(&1 == ""))
      |> Enum.sort()
      |> Enum.uniq()
      |> then(&if(&1 == [], do: nil, else: &1))

  defp tag_set(_), do: nil

  defp do_delegate(parent_job_id, delegate_actor, route_info, goal, params, from_actor, need) do
    max_steps = Map.get(params, "max_steps") || @max_sub_steps
    dispatch_causation_id = Map.get(params, "causation_id")

    Logger.info(
      "[delegate] #{parent_job_id} → delegating '#{String.slice(goal, 0, 60)}' to #{delegate_actor || "generic"}"
    )

    {effective_goal, interceptors} = preprocess(goal, delegate_actor, parent_job_id)
    root_goal = root_goal_for(parent_job_id)
    sub_steps = max(min(max_steps, @max_sub_steps), @min_sub_steps)
    delegation_event_id = Ecto.UUID.generate()
    correlation_id = correlation_id_for(parent_job_id)

    if interceptors != [] do
      EventLog.append(
        "job:#{parent_job_id}",
        "delegation_preprocessed",
        %{
          delegate_actor: delegate_actor,
          original_goal: String.slice(goal, 0, 200),
          preprocessed_goal: String.slice(effective_goal, 0, 400),
          interceptors: interceptors
        },
        correlation_id: correlation_id
      )
    end

    work_key = work_key(route_info, delegate_actor)
    store_scope = operator_store_scope(parent_job_id, params, delegate_actor, correlation_id)

    spawn_args = %{
      parent_job_id: parent_job_id,
      delegate_actor: delegate_actor,
      route_info: route_info,
      effective_goal: effective_goal,
      goal: goal,
      params: params,
      from_actor: from_actor,
      need: need,
      sub_steps: sub_steps,
      delegation_event_id: delegation_event_id,
      dispatch_causation_id: dispatch_causation_id,
      correlation_id: correlation_id,
      root_goal: root_goal,
      work_key: work_key,
      store_scope: store_scope
    }

    case own_ended_same_work(parent_job_id, goal) do
      {prior_step, prior_value} ->
        already_ran(parent_job_id, goal, prior_step, prior_value, correlation_id)

      nil ->
        if async_requested?(params) do
          start_async(spawn_args)
        else
          run_blocking(spawn_args)
        end
    end
  end

  defp own_ended_same_work(parent_job_id, goal) do
    key = normalize_goal(goal)

    if key == "" do
      nil
    else
      turns = ContextBuffer.get(parent_job_id)

      steps =
        for t <- turns,
            t.role == "tool_call",
            Map.get(t.meta, :tool_name) == "delegate",
            {:ok, %{"params" => %{"goal" => g}}} <- [decode_turn(t.content)],
            is_binary(g) and normalize_goal(g) == key,
            do: Map.get(t.meta, :step)

      turns
      |> Enum.filter(fn t ->
        t.role == "observation" and Map.get(t.meta, :tool_name) == "delegate" and
          Map.get(t.meta, :step) in steps and ended_delegate_value?(t.content)
      end)
      |> List.last()
      |> case do
        %{meta: meta, content: %{value: value}} -> {Map.get(meta, :step), value}
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp decode_turn(content) when is_binary(content), do: Jason.decode(content)
  defp decode_turn(%{} = content), do: {:ok, content}
  defp decode_turn(_), do: :error

  defp ended_delegate_value?(%{ok: true, value: %{sub_job_id: id} = v}) when is_binary(id) do
    not (Map.get(v, :async) == true) and
      ((Map.get(v, :status) == "partial" and is_binary(Map.get(v, :halt))) or
         Map.get(v, :completed) == true)
  end

  defp ended_delegate_value?(_), do: false

  defp already_ran(parent_job_id, goal, prior_step, prior_value, correlation_id) do
    sub_job_id = Map.get(prior_value, :sub_job_id)

    status =
      Map.get(prior_value, :status) ||
        if(Map.get(prior_value, :completed) == true, do: "complete", else: "ended")

    EventLog.append(
      "job:#{parent_job_id}",
      "delegation_already_ran",
      %{
        sub_job: sub_job_id,
        status: status,
        step: prior_step,
        goal: String.slice(goal, 0, 200)
      },
      correlation_id: correlation_id
    )

    Logger.info(
      "[delegate] #{parent_job_id} → '#{String.slice(goal, 0, 60)}' already ran as #{sub_job_id} (#{status}); not started again"
    )

    {:ok,
     prior_value
     |> Map.drop([:async_job_id, :async, :route, :joined_job, :already_started])
     |> Map.merge(%{route: :already_ran, already_ran: sub_job_id})
     |> Map.update(:note, "", fn n ->
       "ALREADY RAN: your own sub-job #{sub_job_id} already ran this exact goal earlier in this job " <>
         "(step #{prior_step}) and ended with status \"#{status}\". This is ITS result again; no new " <>
         "sub-job was started, because repeating an unchanged goal re-runs the same effects for the " <>
         "same outcome. Use this result. If the goal must be done differently, delegate a DIFFERENT " <>
         "goal that says what should change." <> if(n in [nil, ""], do: "", else: " " <> n)
     end)}
  end

  defp run_blocking(%{
         parent_job_id: parent_job_id,
         delegate_actor: delegate_actor,
         route_info: route_info,
         effective_goal: effective_goal,
         goal: goal,
         params: params,
         from_actor: from_actor,
         need: need,
         sub_steps: sub_steps,
         delegation_event_id: delegation_event_id,
         dispatch_causation_id: dispatch_causation_id,
         correlation_id: correlation_id,
         root_goal: root_goal,
         work_key: work_key,
         store_scope: store_scope
       }) do
    result =
      case need do
        %{outcome: :in_flight, mode: :enact, job_id: sibling_id} ->
          Logger.info(
            "[delegate] #{parent_job_id} → joining in-flight #{sibling_id} for '#{work_key}'"
          )

          EventLog.append(
            "job:#{parent_job_id}",
            "delegation_joined",
            %{
              joined_job: sibling_id,
              capability: work_key,
              actor: need[:actor_id]
            },
            correlation_id: correlation_id
          )

          record_async_spawn(
            spawn_record_args(
              parent_job_id,
              delegate_actor,
              route_info,
              goal,
              params,
              from_actor,
              sub_steps,
              delegation_event_id,
              dispatch_causation_id,
              correlation_id,
              root_goal
            ),
            sibling_id,
            %{joined: true, collected: true, blocking: true}
          )

          wait_for_completion(sibling_id, on_park: :wait, join: true)
          |> annotate_joined(sibling_id, need)

        _ ->
          run_sub_job(
            parent_job_id,
            delegate_actor,
            {effective_goal, goal},
            sub_steps,
            delegation_event_id,
            correlation_id,
            root_goal,
            work_key,
            store_scope,
            fanout_depth: fanout_depth(parent_job_id),
            work_tags: Map.get(params, "work_tags")
          )
          |> annotate_generic_route(route_info, need)
          |> annotate_salvaged_route(route_info, delegate_actor)
          |> annotate_in_flight(need)
          |> annotate_advice(
            need,
            spawn_record_args(
              parent_job_id,
              delegate_actor,
              route_info,
              goal,
              params,
              from_actor,
              sub_steps,
              delegation_event_id,
              dispatch_causation_id,
              correlation_id,
              root_goal
            )
          )
      end

    if bond_recordable?(from_actor, delegate_actor) do
      ExpertiseDirectoryServer.record_interaction(from_actor, delegate_actor)
    end

    append_delegation_event(
      parent_job_id,
      %{
        delegate_actor: delegate_actor,
        route_info: route_info,
        goal: goal,
        root_goal: root_goal,
        sub_steps: sub_steps,
        input_shape: input_shape(params),
        delegation_event_id: delegation_event_id,
        dispatch_causation_id: dispatch_causation_id,
        correlation_id: correlation_id
      },
      result,
      %{}
    )

    result
  end

  defp append_delegation_event(parent_job_id, spawn, result, extra) do
    EventLog.append(
      "job:#{parent_job_id}",
      "delegation",
      Map.merge(
        %{
          delegate_actor: spawn.delegate_actor,
          route_info: spawn.route_info,
          goal: String.slice(spawn.goal || "", 0, 200),
          root_goal: root_goal_clip(spawn.root_goal),
          sub_steps: spawn.sub_steps,
          outcome: delegation_outcome(result),
          input_shape: spawn.input_shape,
          output_shape: output_shape(result),
          child_verdict: child_frame(result, :verdict),
          child_failures: result |> child_frame(:failures) |> List.wrap() |> length()
        },
        extra
      ),
      event_id: spawn.delegation_event_id,
      causation_id: spawn.dispatch_causation_id,
      correlation_id: spawn.correlation_id
    )
  end

  defp async_requested?(params),
    do: async_enabled?() and Map.get(params, "wait") in [false, "false"]

  @doc false
  def async_enabled?, do: Application.get_env(:crane, :delegate_async_mode, :active) == :active
  @doc false
  def fanout_depth(job_id) do
    case safe_job_meta(job_id) do
      %{fanout_depth: d} when is_integer(d) and d >= 0 -> d
      _ -> 0
    end
  end

  @doc false
  def fanout_depth_limit, do: Application.get_env(:crane, :delegate_fanout_depth, 1)
  @doc false
  def root_goal_clip(nil), do: nil

  def root_goal_clip(root_goal) when is_binary(root_goal),
    do: root_goal |> Crane.Channels.Intake.original_message() |> String.slice(0, 200)

  def root_goal_clip(_), do: nil

  defp start_async(%{parent_job_id: parent_job_id, need: need} = args) do
    uncollected =
      parent_job_id |> async_delegations() |> Enum.count(fn {_id, rec} -> not rec[:collected] end)

    depth = fanout_depth(parent_job_id)

    cond do
      depth >= fanout_depth_limit() ->
        EventLog.append(
          "job:#{parent_job_id}",
          "fanout_refused",
          %{
            reason: :depth,
            fanout_depth: depth,
            limit: fanout_depth_limit(),
            goal: String.slice(args.goal, 0, 200)
          },
          correlation_id: args.correlation_id
        )

        {:error, :schema,
         "you are one of the concurrent sub-jobs your requester started (fan-out depth #{depth}), and a concurrent " <>
           "sub-job does not fan out again — the requester owns the width of this work. Do this part yourself, or " <>
           "delegate it with wait true (one sub-job at a time, its result returned to you). If the part genuinely " <>
           "needs splitting, end with status \"partial\" saying which pieces, so your requester can start them."}

      uncollected >= @max_async_children ->
        {:error, :schema,
         "this job already holds #{uncollected} concurrent sub-jobs it has not collected (max #{@max_async_children}) — " <>
           "collect them first: delegate with join_job_ids listing their ids"}

      match?(%{outcome: :in_flight, mode: :enact, job_id: _}, need) ->
        sibling_id = need.job_id

        EventLog.append(
          "job:#{parent_job_id}",
          "delegation_joined",
          %{
            joined_job: sibling_id,
            capability: args.work_key,
            actor: need[:actor_id],
            async: true
          },
          correlation_id: args.correlation_id
        )

        record_async_spawn(args, sibling_id, %{joined: true})

        {:ok,
         async_started_result(sibling_id, args)
         |> Map.merge(%{route: :joined, joined_job: sibling_id})
         |> Map.update(
           :result,
           "",
           &(&1 <>
               " JOINED: job #{sibling_id} (#{need[:actor_id] || "generic"}) was already producing this for the same request; no duplicate was started — collect its result with join_job_ids.")
         )}

      (dup =
         own_uncollected_same_work(parent_job_id, args.goal, Map.get(args.params, "work_tags"))) !=
          nil ->
        {dup_id, dup_rec} = dup

        EventLog.append(
          "job:#{parent_job_id}",
          "delegation_already_started",
          %{
            sub_job: dup_id,
            goal: String.slice(args.goal, 0, 200),
            matched_on: dup_rec[:matched_on]
          },
          correlation_id: args.correlation_id
        )

        {:ok,
         async_started_result(dup_id, args)
         |> Map.merge(%{route: :already_started, already_started: dup_id})
         |> Map.put(
           :result,
           "ALREADY STARTED: your own sub-job #{dup_id} is already running this piece (same " <>
             "#{dup_rec[:matched_on]}) and has not been collected — no duplicate was started. Collect it with " <>
             "join_job_ids [\"#{dup_id}\", ...] together with your other sub-jobs."
         )}

      true ->
        case run_sub_job(
               parent_job_id,
               args.delegate_actor,
               {args.effective_goal, args.goal},
               args.sub_steps,
               args.delegation_event_id,
               args.correlation_id,
               args.root_goal,
               args.work_key,
               args.store_scope,
               wait: false,
               fanout_depth: depth + 1,
               work_tags: Map.get(args.params, "work_tags")
             ) do
          {:started, sub_job_id} ->
            record_async_spawn(args, sub_job_id, %{})
            record_advice_referral(args, need)

            EventLog.append(
              "job:#{parent_job_id}",
              "delegation_started",
              %{
                sub_job: sub_job_id,
                delegate_actor: args.delegate_actor,
                route_info: args.route_info,
                goal: String.slice(args.goal, 0, 200),
                root_goal: root_goal_clip(args.root_goal),
                sub_steps: args.sub_steps,
                async: true,
                input_shape: input_shape(args.params)
              },
              causation_id: args.dispatch_causation_id,
              correlation_id: args.correlation_id
            )

            {:ok, async_started_result(sub_job_id, args)}

          {:error, _, _} = err ->
            err

          other ->
            {:error, :execution, "unexpected spawn result: #{inspect(other)}"}
        end
    end
  end

  defp own_uncollected_same_work(parent_job_id, goal, work_tags) do
    key = normalize_goal(goal)
    tags = tag_set(work_tags)

    parent_job_id
    |> async_delegations()
    |> Enum.reject(fn {_id, rec} -> rec[:collected] or rec[:joined] end)
    |> Enum.find_value(fn {id, rec} ->
      cond do
        key != "" and rec[:goal_key] == key -> {id, Map.put(rec, :matched_on, "goal")}
        tags != nil and rec[:work_tags] == tags -> {id, Map.put(rec, :matched_on, "work_tags")}
        true -> nil
      end
    end)
  end

  defp async_started_result(sub_job_id, args) do
    %{
      sub_job_id: sub_job_id,
      async_job_id: sub_job_id,
      async: true,
      completed: false,
      status: "running",
      delegate_actor: args.delegate_actor,
      result:
        "sub-job #{sub_job_id} started for #{args.delegate_actor || "a generic agent"} and is running " <>
          "concurrently with you — it is NOT finished and nothing of it is known yet. Start any other " <>
          "independent sub-tasks now the same way (wait false), then collect all of them with ONE " <>
          "delegate call: join_job_ids [\"#{sub_job_id}\", ...]. Its result reaches you only through that join; " <>
          "do not start a duplicate and do not report its work as done before the join returns it."
    }
    |> maybe_put(:note, salvage_note(args.route_info, args.delegate_actor))
  end

  defp record_async_spawn(args, sub_job_id, extra) do
    rec =
      Map.merge(
        %{
          delegate_actor: args.delegate_actor,
          route_info: args.route_info,
          goal: String.slice(args.goal, 0, 200),
          goal_key: normalize_goal(args.goal),
          work_tags: tag_set(Map.get(args.params, "work_tags")),
          root_goal: args.root_goal,
          sub_steps: args.sub_steps,
          input_shape: input_shape(args.params),
          delegation_event_id: args.delegation_event_id,
          dispatch_causation_id: args.dispatch_causation_id,
          correlation_id: args.correlation_id,
          from_actor: args.from_actor,
          started_at: DateTime.to_iso8601(DateTime.utc_now()),
          collected: false
        },
        extra
      )

    existing = async_delegations(args.parent_job_id)

    ContextBuffer.merge_job_meta(args.parent_job_id, %{
      async_delegations: Map.put(existing, sub_job_id, rec)
    })

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp async_delegations(parent_job_id) do
    case safe_job_meta(parent_job_id) do
      %{async_delegations: %{} = m} -> m
      _ -> %{}
    end
  end

  defp mark_collected(parent_job_id, ids) do
    existing = async_delegations(parent_job_id)

    updated =
      Enum.reduce(ids, existing, fn id, acc ->
        case Map.get(acc, id) do
          %{} = rec -> Map.put(acc, id, Map.put(rec, :collected, true))
          _ -> acc
        end
      end)

    ContextBuffer.merge_job_meta(parent_job_id, %{async_delegations: updated})
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @doc false
  def collect(parent_job_id, ids) do
    ids =
      ids
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    own = async_delegations(parent_job_id)

    foreign =
      Enum.reject(ids, fn id -> Map.has_key?(own, id) or lineage_member?(parent_job_id, id) end)

    cond do
      not async_enabled?() ->
        {:error, :schema,
         "concurrent delegation is disabled on this node (delegate_async_mode :off): every delegate call runs to " <>
           "completion and returns its result directly, so there is nothing to collect — use the results you already have"}

      ids == [] ->
        {:error, :schema, "join_job_ids must name at least one sub-job id"}

      foreign != [] ->
        {:error, :schema,
         Crane.Naming.message(
           "job(s) #{Enum.join(foreign, ", ")} were not delegated by this job or its lineage — only your own " <>
             "concurrent sub-jobs (started with wait false) can be collected",
           hd(foreign),
           Map.keys(own),
           kind: :job_id
         )}

      true ->
        do_collect(parent_job_id, ids, own)
    end
  end

  defp do_collect(parent_job_id, ids, own) do
    deadline = System.monotonic_time(:millisecond) + @sub_job_timeout_ms
    {finished, parked, pending} = collect_loop(ids, %{}, deadline)

    case build_collect_result(ids, finished, parked, pending) do
      {:ok, result} ->
        record_collected(parent_job_id, own, finished, result)
        {:ok, result}

      {:error, e} ->
        EventLog.append("job:#{parent_job_id}", "delegations_collect_failed", %{
          joined: ids,
          finished: Map.keys(finished),
          error: Exception.message(e)
        })

        Logger.error(
          "[delegate] collect: result could not be built (#{Exception.message(e)}); nothing marked collected"
        )

        {:error, :execution,
         "collecting #{Enum.join(ids, ", ")} failed while assembling the results (#{Exception.message(e)}); " <>
           "no sub-job was marked collected — call join_job_ids again with the same ids"}
    end
  end

  defp build_collect_result(ids, finished, parked, pending) do
    results =
      Enum.map(ids, fn id ->
        cond do
          Map.has_key?(finished, id) -> child_result_map(id, finished[id])
          (p = List.keyfind(parked, id, 0)) != nil -> child_result_map(id, elem(p, 1))
          true -> %{sub_job_id: id, status: "running", completed: false}
        end
      end)

    parked_ids = Enum.map(parked, &elem(&1, 0))

    all_complete? =
      pending == [] and parked == [] and Enum.all?(results, &(&1[:status] == "complete"))

    status =
      cond do
        parked != [] -> "needs_input"
        pending != [] -> "partial"
        all_complete? -> "complete"
        true -> "partial"
      end

    {:ok,
     %{
       joined: ids,
       results: results,
       pending: pending,
       needs_input: parked_ids,
       completed: all_complete?,
       status: status,
       result: collect_summary(results, pending, parked_ids),
       note: collect_note(results, pending, parked)
     }}
  rescue
    e -> {:error, e}
  end

  defp record_collected(parent_job_id, own, finished, result) do
    Enum.each(finished, fn {id, res} ->
      try do
        case Map.get(own, id) do
          %{collected: false} = spawn ->
            note_result_unless_parked(id, res)
            append_delegation_event(parent_job_id, spawn, res, %{async: true, sub_job: id})

            if bond_recordable?(spawn[:from_actor], spawn[:delegate_actor]) do
              ExpertiseDirectoryServer.record_interaction(
                spawn[:from_actor],
                spawn[:delegate_actor]
              )
            end

          _ ->
            :ok
        end
      rescue
        e ->
          Logger.warning(
            "[delegate] collect: bookkeeping for #{id} failed: #{Exception.message(e)}"
          )
      catch
        :exit, r ->
          Logger.warning("[delegate] collect: bookkeeping for #{id} exited: #{inspect(r)}")
      end
    end)

    mark_collected(parent_job_id, Map.keys(finished))

    EventLog.append("job:#{parent_job_id}", "delegations_collected", %{
      joined: result.joined,
      finished: Map.keys(finished),
      pending: result.pending,
      needs_input: result.needs_input,
      status: result.status
    })

    :ok
  end

  defp collect_loop(pending, finished, deadline) do
    {still, finished, parked} =
      Enum.reduce(pending, {[], finished, []}, fn id, {still, fin, parked} ->
        case child_state(id) do
          {:finished, result} -> {still, Map.put(fin, id, result), parked}
          {:parked, result} -> {still, fin, [{id, result} | parked]}
          :running -> {[id | still], fin, parked}
        end
      end)

    still = Enum.reverse(still)

    cond do
      parked != [] or still == [] ->
        {finished, Enum.reverse(parked), still}

      System.monotonic_time(:millisecond) >= deadline ->
        Logger.warning(
          "[delegate] collect: #{Enum.join(still, ", ")} still running at the 1 h bound"
        )

        {finished, [], still}

      true ->
        :timer.sleep(@collect_poll_ms)
        collect_loop(still, finished, deadline)
    end
  end

  defp child_state(id) do
    case Crane.StepBudget.status(id) do
      {:error, :not_registered} ->
        {:finished, extract_result(id)}

      %{halted: true} ->
        Crane.StepBudget.done(id)
        {:finished, extract_result(id)}

      _active ->
        cond do
          not worker_alive?(id) ->
            Logger.info("[delegate] collect: #{id} has no live worker — reading its result")
            {:finished, extract_result(id)}

          (parked = parked_state(id)) != nil ->
            {:parked, parked_result(id, parked)}

          true ->
            :running
        end
    end
  end

  defp child_result_map(id, {:ok, %{} = m}),
    do: m |> Map.put(:sub_job_id, id) |> Map.put(:status, child_status({:ok, m}))

  defp child_result_map(id, {:error, class, msg}),
    do: %{
      sub_job_id: id,
      status: "failed",
      completed: false,
      failure_class: class,
      error: to_string(msg)
    }

  defp child_result_map(id, other),
    do: %{sub_job_id: id, status: "failed", completed: false, error: inspect(other)}

  defp child_status({:ok, %{needs_input: true}}), do: "needs_input"
  defp child_status({:ok, %{completed: true}}), do: "complete"
  defp child_status({:ok, %{status: s}}) when s in ["partial", "blocked"], do: s
  defp child_status({:ok, _}), do: "partial"
  defp child_status(_), do: "failed"

  defp collect_summary(results, pending, parked_ids) do
    lines =
      results
      |> Enum.reject(&(&1.sub_job_id in pending))
      |> Enum.map(fn r ->
        body = r[:result] || r[:error] || r[:question] || ""
        "#{r.sub_job_id} [#{r.status}]: #{body |> safe_text() |> String.slice(0, 600)}"
      end)

    head =
      "collected #{length(results) - length(pending)} of #{length(results)} concurrent sub-job(s)" <>
        if(pending != [], do: "; still running: #{Enum.join(pending, ", ")}", else: "") <>
        if(parked_ids != [],
          do: "; waiting on your answer: #{Enum.join(parked_ids, ", ")}",
          else: ""
        )

    Enum.join([head | lines], "\n")
  end

  @doc false
  def safe_text(nil), do: ""
  def safe_text(b) when is_binary(b), do: b
  def safe_text(%{result: r}) when r != nil, do: safe_text(r)
  def safe_text(%{"result" => r}) when r != nil, do: safe_text(r)

  def safe_text(other) do
    to_string(other)
  rescue
    _ -> inspect(other, limit: 50, printable_limit: 600)
  end

  defp collect_note(results, pending, parked) do
    parts =
      [
        if(parked != [],
          do:
            "sub-job(s) #{parked |> Enum.map(&elem(&1, 0)) |> Enum.join(", ")} are PARKED with a question for you (see their " <>
              "entries): answer each with delegate resume_job_id + the answer as the goal, then collect the rest again"
        ),
        if(pending != [],
          do:
            "sub-job(s) #{Enum.join(pending, ", ")} are still running after the wait bound — do what does not depend " <>
              "on them, collect them again later with join_job_ids, and never start a duplicate"
        ),
        if(Enum.any?(results, &(&1[:status] in ["partial", "blocked", "failed"])),
          do:
            "a sub-job that ended partial/blocked/failed did NOT complete its goal — read its entry's note; do not " <>
              "present its work as completed"
        )
      ]
      |> Enum.reject(&is_nil/1)

    case parts do
      [] -> "every collected sub-job completed; each entry carries its own result and record"
      ps -> Enum.join(ps, ". ")
    end
  end

  defp child_frame({:ok, %{} = result}, key), do: Map.get(result, key)
  defp child_frame(_, _), do: nil

  defp delegation_outcome({:ok, %{needs_input: true}}), do: :needs_input
  defp delegation_outcome({:ok, %{completed: true}}), do: :success
  defp delegation_outcome({:ok, _}), do: :partial
  defp delegation_outcome(_), do: :failure
  @doc false
  def annotate_generic_route({:ok, result}, %{via: :not_found, capability: capability}, need)
      when is_map(result) do
    note =
      case need do
        %{outcome: :unstaffed, holders: [_ | _] = holders} ->
          "capability '#{capability}' IS declared by " <>
            Enum.map_join(holders, ", ", &"#{&1.id} (#{&1.status})") <>
            ", but none is in a routable status, so this ran as a GENERIC agent rather than a " <>
            "specialist — do NOT report the capability as missing or unregistered; weigh the " <>
            "answer accordingly"

        _ ->
          case ExpertiseDirectoryServer.record_holders(capability) do
            [_ | _] = records ->
              "capability '#{capability}' is declared only by " <>
                Enum.map_join(
                  records,
                  ", ",
                  &"'#{&1.id}' (a #{&1.type} record: agency_level 0, no module)"
                ) <>
                ", which is not an agent, so no specialist can be given this work — this ran as a " <>
                "GENERIC agent; weigh its answer accordingly"

            [] ->
              "no actor holds capability '#{capability}' — this ran as a GENERIC agent, not a " <>
                "specialist; weigh its answer accordingly"
          end
      end

    need_map = if is_map(need), do: Needs.render(need), else: nil

    {:ok,
     result
     |> Map.put(:route, :generic)
     |> Map.update(:note, note, &(&1 <> ". " <> note))
     |> then(fn r -> if need_map, do: Map.put(r, :unresolved_need, need_map), else: r end)}
  end

  def annotate_generic_route(result, _route_info, _need), do: result

  defp annotate_in_flight({:ok, result}, %{outcome: :in_flight, mode: :observe} = need)
       when is_map(result) do
    {:ok, Map.put(result, :in_flight_sibling, Needs.render(need))}
  end

  defp annotate_in_flight(result, _need), do: result

  defp spawn_record_args(
         parent_job_id,
         delegate_actor,
         route_info,
         goal,
         params,
         from_actor,
         sub_steps,
         delegation_event_id,
         dispatch_causation_id,
         correlation_id,
         root_goal
       ) do
    %{
      parent_job_id: parent_job_id,
      delegate_actor: delegate_actor,
      route_info: route_info,
      goal: goal,
      params: params,
      from_actor: from_actor,
      sub_steps: sub_steps,
      delegation_event_id: delegation_event_id,
      dispatch_causation_id: dispatch_causation_id,
      correlation_id: correlation_id,
      root_goal: root_goal
    }
  end

  defp annotate_advice({:ok, result}, %{advice: %{} = advice} = need, args) when is_map(result) do
    record_advice_referral(args, need)
    {:ok, Map.put(result, :in_flight_sibling, advice)}
  end

  defp annotate_advice(result, _need, _args), do: result

  defp record_advice_referral(args, %{advice: %{job_id: sibling}}) when is_binary(sibling) do
    unless Map.has_key?(async_delegations(args.parent_job_id), sibling) do
      record_async_spawn(args, sibling, %{referral: true, collected: true})
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp record_advice_referral(_, _), do: :ok

  @monitor_re ~r/\b(monitor|await|wait for|watch|poll|check (?:the )?(?:status|completion|progress)|collect(?: the)? results?|retrieve (?:its|their|the) results?)\b/i

  defp refuse_monitor_goal(parent_job_id, goal) do
    ids = Crane.WorkIdentity.handles(goal).job_ids |> MapSet.to_list()

    if ids != [] and Regex.match?(@monitor_re, goal) do
      own = async_delegations(parent_job_id)

      owned =
        Enum.filter(ids, fn short ->
          Enum.any?(Map.keys(own), &String.starts_with?(&1, short <> "-")) or
            Enum.any?(Map.keys(own), &(&1 == short)) or
            lineage_prefix_member?(parent_job_id, short)
        end)

      if owned == ids do
        EventLog.append("job:#{parent_job_id}", "fanout_refused", %{
          reason: :monitor_goal,
          jobs: ids,
          goal: String.slice(goal, 0, 200)
        })

        full =
          Enum.flat_map(ids, fn short ->
            Enum.filter(Map.keys(own), &String.starts_with?(&1, short <> "-"))
          end)

        {:error, :schema,
         "do not delegate the monitoring of your own sub-jobs: #{Enum.join(ids, ", ")} #{if length(ids) == 1, do: "is", else: "are"} " <>
           "yours (or in your lineage), and a sub-job started to watch them would only wait on them for you. " <>
           "Collect them directly: delegate with join_job_ids #{inspect(if full == [], do: ids, else: full)} and no goal."}
      else
        :ok
      end
    else
      :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp lineage_prefix_member?(parent_job_id, short) do
    Crane.WorkRegistry.all()
    |> Enum.any?(fn e ->
      String.starts_with?(e.job_id, short <> "-") and parent_job_id in e.lineage and
        e.job_id != parent_job_id
    end)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp annotate_joined({:ok, result}, sibling_id, need) when is_map(result) do
    note =
      "JOINED: job #{sibling_id} (#{need[:actor_id] || "generic"}) was already producing this for the same " <>
        "request; this is ITS result, no duplicate sub-job was started"

    {:ok,
     result
     |> Map.put(:route, :joined)
     |> Map.put(:joined_job, sibling_id)
     |> Map.update(:note, note, &(&1 <> ". " <> note))}
  end

  defp annotate_joined({:error, class, msg}, sibling_id, _need),
    do: {:error, class, "joined in-flight job #{sibling_id}: " <> to_string(msg)}

  defp annotate_joined(other, _, _), do: other
  @doc false
  @spec bond_recordable?(term(), term()) :: boolean()
  def bond_recordable?(from, to) do
    is_binary(to) and to != "" and is_binary(from) and from != "" and from != to and
      not channel_actor?(from)
  end

  @doc false
  def work_key(%{capability: c}, _actor) when is_binary(c) and c != "", do: c
  def work_key(_route_info, actor) when is_binary(actor) and actor != "", do: "actor:" <> actor
  def work_key(_, _), do: nil

  defp need_for(_parent, nil, _route_info, _actor, _goal, _from, _params), do: nil

  defp need_for(parent_job_id, work_key, route_info, delegate_actor, goal, from_actor, params) do
    route =
      case route_info do
        %{via: :not_found} -> {:not_found}
        %{via: via} when via in [:connection, :neighborhood, :directory] -> {via, delegate_actor}
        _ -> {:directory, delegate_actor}
      end

    Needs.resolve(work_key,
      job_id: parent_job_id,
      from_actor: from_actor,
      goal: goal,
      work_tags: Map.get(params, "work_tags"),
      seam: :delegate,
      route: route,
      channel: ContextBuffer.get_job_meta(parent_job_id)[:channel]
    )
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @delegation_grounding_preamble """
  [System state at delegation time]
  The following is live state, authoritative for what it lists — answer \
  from it, not from your role description or general knowledge. Each \
  section's first line says what it covers; an item a section says it did \
  not show is not shown, not absent. If the answer is not in this data, \
  say so.
  """

  @delegation_runtime_preamble """
  [Runtime ground truth at delegation time]
  The module/file facts below were computed mechanically by the running \
  BEAM node when this task was delegated, before any step of it ran (each \
  line says when) — authoritative for this instance as of that time, no \
  tool call needed. Answer presence/loaded/existence questions from them \
  verbatim. Do NOT claim to have run Code.ensure_loaded?, code analysis, \
  or file checks yourself; if a module or file asked about is not listed, \
  say the check was not performed rather than inventing a result. Your own \
  later tool result about the same path (file_write, file_read, code_act) \
  is newer and supersedes these lines.
  """

  @doc false
  @spec preprocess(String.t(), String.t() | nil, String.t()) :: {String.t(), [atom()]}
  def preprocess(goal, _delegate_actor, _parent_job_id) do
    sections =
      [
        state_grounding_section(goal),
        runtime_grounding_section(goal),
        channel_tools_section(goal),
        placeholder_input_section(goal)
      ]
      |> Enum.reject(&is_nil/1)

    case sections do
      [] ->
        {goal, []}

      _ ->
        {labels, texts} = Enum.unzip(sections)
        enriched = Enum.join(texts, "\n\n") <> "\n\n[Original task]\n" <> goal
        {enriched, labels}
    end
  end

  defp state_grounding_section(goal) do
    if Crane.Channels.Intake.state_query?(goal) do
      snapshot =
        try do
          Crane.Channels.Intake.state_snapshot(goal)
        rescue
          _ -> nil
        catch
          :exit, _ -> nil
        end

      if snapshot && snapshot != "" do
        {:state_query_grounding, @delegation_grounding_preamble <> snapshot}
      end
    end
  end

  defp runtime_grounding_section(goal) do
    if Crane.Channels.Intake.runtime_query?(goal) do
      truth =
        try do
          Crane.Channels.Intake.runtime_truth(goal, moment: "delegation")
        rescue
          _ -> nil
        catch
          :exit, _ -> nil
        end

      if truth && truth != "" do
        {:runtime_truth_grounding, @delegation_runtime_preamble <> truth}
      end
    end
  end

  @delegation_channel_tools_preamble """
  [Channel tool permissions at delegation time]
  The lines below are the enforced deny-by-default channel allowlist — \
  authoritative, read mechanically. Answer which-tools-can-run-where \
  questions from them verbatim; never claim an unlisted tool can be \
  called from a gated channel.
  """
  @placeholder_patterns [
    ~r{(?:^|[\s"'`(=])/?path/to/\S*}i,
    ~r/<(?:path|file|image|input|your)[^>\s]*>/i,
    ~r/\bexample\.(?:com|org|net)\b/i,
    ~r/\bplaceholder\b/i
  ]

  defp placeholder_input_section(goal) do
    case Enum.find_value(@placeholder_patterns, fn re ->
           case Regex.run(re, goal) do
             [m | _] -> String.trim(m)
             _ -> nil
           end
         end) do
      nil ->
        nil

      match ->
        {:placeholder_input_check,
         "[Input check] This goal contains '#{match}', which looks like an unresolved " <>
           "template placeholder, not a real input. Verify the input actually exists " <>
           "before acting on it; if you have no real input, report that as your result " <>
           "(done with status \"blocked\") instead of delegating further."}
    end
  end

  defp channel_tools_section(goal) do
    if Crane.Channels.Intake.channel_tools_query?(goal) do
      truth =
        try do
          Crane.Channels.Intake.channel_tools_truth(goal)
        rescue
          _ -> nil
        catch
          :exit, _ -> nil
        end

      if truth && truth != "" do
        {:channel_tools_grounding, @delegation_channel_tools_preamble <> truth}
      end
    end
  end

  defp payload_shape(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), value_shape(v)} end)
  end

  defp payload_shape(_), do: nil

  defp value_shape(v) when is_binary(v), do: %{type: "string", size: byte_size(v)}
  defp value_shape(v) when is_integer(v), do: %{type: "integer"}
  defp value_shape(v) when is_float(v), do: %{type: "float"}
  defp value_shape(v) when is_boolean(v), do: %{type: "boolean"}

  defp value_shape(v) when is_map(v),
    do: %{type: "map", keys: Map.keys(v) |> Enum.map(&to_string/1)}

  defp value_shape(v) when is_list(v), do: %{type: "list", length: length(v)}
  defp value_shape(nil), do: %{type: "nil"}
  defp value_shape(v) when is_atom(v), do: %{type: "atom", value: Atom.to_string(v)}
  defp value_shape(_), do: %{type: "other"}

  defp input_shape(params) do
    params
    |> Map.drop(["__job_id__", "causation_id"])
    |> payload_shape()
  end

  defp output_shape({:ok, result}) when is_map(result), do: payload_shape(result)
  defp output_shape({:error, kind, _msg}), do: %{type: "error", kind: to_string(kind)}
  defp output_shape(_), do: nil
  defp refusal_check(_reason, :ok, _job, _actor, _route, _goal, _params), do: :ok

  defp refusal_check(
         reason,
         {:error, _, _} = refusal,
         parent_job_id,
         delegate_actor,
         route_info,
         goal,
         params
       ) do
    EventLog.append("job:#{parent_job_id}", "delegation_refused", %{
      delegate_actor: delegate_actor,
      route_info: route_info,
      goal: String.slice(goal, 0, 200),
      reason: reason,
      input_shape: input_shape(params)
    })

    refusal
  end

  @doc false
  def refuse_unstaffed_capability(%{outcome: :unstaffed, disposition: :admitted}), do: :ok

  def refuse_unstaffed_capability(
        %{outcome: :unstaffed, capability: capability, holders: holders} = need
      ) do
    {:error, :schema,
     "no routable actor holds capability '#{capability}' — it is DECLARED by " <>
       Enum.map_join(holders, ", ", &"#{&1.id} (#{&1.status})") <>
       " and unstaffed, so this delegation would NOT reach a specialist: the sub-job would run " <>
       "as a generic agent. Delegating again will produce the same non-answer. " <>
       String.trim(to_string(need[:next] || ""))}
  end

  def refuse_unstaffed_capability(_), do: :ok

  defp reroute_if_admitted(
         %{outcome: :unstaffed, disposition: :admitted},
         %{capability: capability} = route_info,
         delegate_actor,
         from_actor
       )
       when is_binary(capability) do
    case resolve_actor(capability, nil, from_actor) do
      {actor, info} when is_binary(actor) ->
        Logger.info("[delegate] '#{capability}' holder admitted mid-call; routing to #{actor}")
        {actor, info}

      _ ->
        {delegate_actor, route_info}
    end
  rescue
    _ -> {delegate_actor, route_info}
  catch
    :exit, _ -> {delegate_actor, route_info}
  end

  defp reroute_if_admitted(_need, route_info, delegate_actor, _from),
    do: {delegate_actor, route_info}

  @doc false
  def refuse_unroutable_target(nil, _route_info), do: :ok

  def refuse_unroutable_target(actor_id, %{via: :explicit}) do
    soul = ExpertiseDirectoryServer.get_soul(actor_id)
    status = soul && to_string(Map.get(soul, :status) || Map.get(soul, "status") || "active")

    cond do
      not is_map(soul) ->
        {:error, :schema,
         Crane.Naming.message(
           "no actor '#{actor_id}' is registered, so nothing was delegated",
           actor_id,
           Crane.Naming.Actors.candidates(),
           kind: :actor,
           extra:
             "Name a registered actor, route by capability instead of by id, or omit actor_id for a generic agent."
         )}

      status in ["active", "idle"] ->
        refuse_non_agent_target(actor_id, soul)

      true ->
        refuse_parked_target(actor_id, soul, status)
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  def refuse_unroutable_target(_actor_id, _route_info), do: :ok

  defp refuse_non_agent_target(actor_id, soul) do
    agency = Map.get(soul, :agency_level) || Map.get(soul, "agency_level") || 0
    module = Map.get(soul, :module) || Map.get(soul, "module")
    type = Map.get(soul, :type) || Map.get(soul, "type") || "actor"

    if agency == 0 and is_nil(module) do
      {:error, :schema,
       "actor '#{actor_id}' exists but is agency_level 0 with no module: — a #{type} record, " <>
         "not an agent, so this delegation would NOT reach it: the sub-job would run as a " <>
         "generic agent merely labelled with its name. Delegating again will produce the " <>
         "same non-answer. For THIS job, route by capability to an acting agent " <>
         "(find_capability shows who is routable) or do the work yourself; raising an " <>
         "actor's agency is a governance act (a peer endorsement, or the orchestrator's " <>
         "audited quorum waiver), not something a delegation can assume."}
    else
      :ok
    end
  end

  defp refuse_parked_target(actor_id, soul, status) do
    staffing =
      if status == "shadow",
        do:
          Needs.reached_shadow([%{id: actor_id, status: status, module: Map.get(soul, :module)}],
            seam: :delegate
          ),
        else: %{line: ""}

    {:error, :schema,
     "actor '#{actor_id}' exists but is status \"#{status}\" — not routable, so this " <>
       "delegation would NOT reach it: the sub-job would run as a generic agent merely " <>
       "labelled with its name. Delegating again will produce the same non-answer. " <>
       String.trim(staffing.line <> " ") <>
       if(staffing.line == "", do: "", else: " ") <>
       "For THIS job, either route by capability to an acting actor (find_capability shows " <>
       "who is routable), or report that the capability's holder is parked — that is the " <>
       "true, useful result."}
  end

  defp refuse_degenerate_goal(parent_job_id, goal) do
    root = cascade_root_for(parent_job_id)

    case Crane.CascadeLedger.check_spawn(goal, root) do
      :ok ->
        :ok

      {:degenerate, info} ->
        signal_cascade_guard(root)

        priors =
          info.priors
          |> Enum.map(fn p -> "  - #{p.job_id}: #{p.result}" end)
          |> Enum.join("\n")

        {:error, :execution,
         "#{info.count} prior attempt(s) at this same goal in the last minutes all ended " <>
           "without completing:\n#{priors}\nDelegating it again would produce another " <>
           "identical answer, not a different one. Act on what the prior attempts already " <>
           "found, or finish with done (status \"blocked\" or \"partial\") reporting the " <>
           "blocker upward — the job that asked holds the authority to change the approach."}
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp signal_cascade_guard(root) do
    Crane.Governance.CascadeGuard.note_signal(:degenerate_spawns, %{root: root})
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp cascade_root_for(job_id) do
    meta = safe_job_meta(job_id) || %{}

    case meta[:correlation_root] do
      root when is_binary(root) and root != "" -> root
      _ -> correlation_id_for(job_id)
    end
  end

  defp refuse_channel_target(nil, _capability), do: :ok

  defp refuse_channel_target(actor_id, capability) do
    soul = ExpertiseDirectoryServer.get_soul(actor_id)
    type = soul && (Map.get(soul, :type) || Map.get(soul, "type"))

    if type == "channel" do
      cap_note =
        if is_binary(capability), do: " (routed via capability '#{capability}')", else: ""

      {:error, :schema,
       "actor '#{actor_id}' is a channel endpoint, not a worker — delegation refused#{cap_note}. " <>
         "Channels route messages; a sub-job cannot run as one. If this task is beyond " <>
         "your own capability (system-level engineering on crane itself, container " <>
         "rebuilds, building a tool that does not exist yet), do not delegate: file the need " <>
         "with capability_request(action: \"file\", capability: <what is missing>, context: " <>
         "<what you needed it for>) — that is the record the gap triage reads and routes to " <>
         "whoever builds it — then finish with what you have and say in your result what you filed."}
    else
      :ok
    end
  end

  defp channel_actor?(nil), do: false

  defp channel_actor?(actor_id) do
    soul = ExpertiseDirectoryServer.get_soul(actor_id)
    type = soul && (Map.get(soul, :type) || Map.get(soul, "type"))
    type == "channel"
  end

  defp extract_parent_context(parent_job_id) do
    turns = ContextBuffer.get(parent_job_id)

    last_result =
      turns
      |> Enum.reverse()
      |> Enum.find(fn t ->
        t.role == "observation" and match?(%{ok: true}, t.content) and
          Map.get(t.meta, :tool_name) != "__llm__"
      end)

    case last_result do
      %{content: %{ok: true, value: value}} ->
        format_context_value(value)

      _ ->
        ""
    end
  end

  @doc false
  defp carry_instructions(payload, parent_job_id, root_goal, channel) do
    case Crane.Jobs.Instructions.carry_for_child(parent_job_id, root_goal, channel) do
      [] -> payload
      units -> Map.put(payload, "constraints", %{"instructions" => units})
    end
  end

  def parent_context_clip(value) when is_binary(value), do: clip_context(value)
  def parent_context_clip(%{result: result}) when is_binary(result), do: clip_context(result)
  def parent_context_clip(%{content: content}) when is_binary(content), do: clip_context(content)

  def parent_context_clip(value) when is_map(value) do
    case Jason.encode(value) do
      {:ok, json} -> clip_context(json)
      _ -> value |> inspect() |> clip_context()
    end
  end

  def parent_context_clip(value), do: value |> inspect() |> clip_context()

  defp format_context_value(value), do: parent_context_clip(value)

  @doc false
  def parent_context_max_chars, do: Crane.LlmPrompt.observation_clip()

  defp clip_context(text) do
    max = parent_context_max_chars()
    len = String.length(text)

    if len > max do
      String.slice(text, 0, max) <>
        "\n[… #{len - max} more characters of the previous result not shown; it is #{len} characters long]"
    else
      text
    end
  end

  defp resolve_actor(capability, explicit_actor_id, from_actor) do
    cond do
      is_binary(explicit_actor_id) and explicit_actor_id != "" ->
        {explicit_actor_id, %{via: :explicit}}

      is_binary(capability) and capability != "" ->
        opts = if is_binary(from_actor) and from_actor != "", do: [from: from_actor], else: []

        case ExpertiseDirectoryServer.route(capability, opts) do
          {:connection, id} -> {id, %{via: :connection, capability: capability}}
          {:neighborhood, id} -> {id, %{via: :neighborhood, capability: capability}}
          {:directory, id} -> {id, %{via: :directory, capability: capability}}
          {:not_found} -> salvage_route(capability)
        end

      true ->
        {nil, %{via: :generic}}
    end
  end

  @doc false
  def salvage_route(capability, opts \\ []) do
    resolve_fn = Keyword.get(opts, :resolve_fn, &CapabilityRouting.resolve/1)
    gate_fn = Keyword.get(opts, :gate_fn, &gated_tool_agent/1)
    miss = {nil, %{via: :not_found, capability: capability}}

    case resolve_fn.(capability) do
      %{outcome: :salvaged, actor_id: id} = r when is_binary(id) and id != "" ->
        {id,
         %{
           via: :salvaged,
           capability: capability,
           rule: r[:rule],
           canonical: r[:capability],
           note: r[:note]
         }}

      %{outcome: :generic, cause: :tool_level, holders: [_ | _] = holders} ->
        tools =
          holders
          |> Enum.map(&(Map.get(&1, "id") || Map.get(&1, :id)))
          |> Enum.filter(&is_binary/1)

        case gate_fn.(tools) do
          {tool, actor, enabled} when is_binary(actor) ->
            {actor,
             %{
               via: :salvaged,
               capability: capability,
               rule: :tool_gated,
               canonical: tool,
               enabled: enabled
             }}

          _ ->
            miss
        end

      _ ->
        miss
    end
  rescue
    e ->
      Crane.FailSoft.record("delegate.salvage_route", e)
      {nil, %{via: :not_found, capability: capability}}
  catch
    :exit, reason ->
      Crane.FailSoft.record("delegate.salvage_route", {:exit, reason})
      {nil, %{via: :not_found, capability: capability}}
  end

  defp gated_tool_agent(tool_ids) do
    fold = fn s -> s |> to_string() |> String.downcase() |> String.replace("-", "_") end

    Enum.find_value(tool_ids, fn id ->
      with tool when is_binary(tool) <-
             Enum.find(Crane.Tool.ActorGate.gated_tools(), &(fold.(&1) == fold.(id))),
           %{enabled: enabled} <- Crane.Tool.ActorGate.refusal(tool, nil),
           [agent] <- Enum.filter(enabled, &acting_agent?/1) do
        {tool, agent, enabled}
      else
        _ -> nil
      end
    end)
  end

  defp acting_agent?(id) do
    case ExpertiseDirectoryServer.get_soul(id) do
      soul when is_map(soul) ->
        CapabilityRouting.kind_of(soul) == :agent and
          to_string(Map.get(soul, :status) || Map.get(soul, "status")) in ["active", "idle"]

      _ ->
        false
    end
  end

  @doc false
  def salvage_note(%{via: :salvaged, rule: :actor_named, capability: c}, actor) do
    "'#{c}' is the id of the acting agent '#{actor}', not a declared capability: this was routed to " <>
      "'#{actor}' as if `actor_id: \"#{actor}\"` had been given. Name an agent in `actor_id`, a kind of work in `capability`"
  end

  def salvage_note(%{via: :salvaged, rule: :tool_gated, capability: c, canonical: tool}, actor) do
    "'#{c}' names the tool '#{tool}', which keeps its own actor list (enabled: #{actor}): a generic agent " <>
      "would have been refused it, so this was routed to '#{actor}', the one agent that may call it"
  end

  def salvage_note(%{via: :salvaged, note: note}, _actor) when is_binary(note) and note != "",
    do: note

  def salvage_note(%{via: :salvaged, capability: c}, actor),
    do: "'#{c}' is declared by no one; rerouted to '#{actor}': check that this is what you meant"

  def salvage_note(_, _), do: nil

  @doc false
  def annotate_salvaged_route({:ok, result}, %{via: :salvaged} = route_info, actor)
      when is_map(result) do
    note = salvage_note(route_info, actor)

    {:ok,
     result
     |> Map.put(:route, :salvaged)
     |> Map.put(:routed_to, actor)
     |> Map.update(:note, note, &(to_string(&1) <> ". " <> note))}
  end

  def annotate_salvaged_route(result, _route_info, _actor), do: result

  defp run_sub_job(
         parent_job_id,
         delegate_actor,
         {goal, original_goal},
         max_steps,
         causation_id,
         correlation_id,
         root_goal,
         work_key,
         store_scope,
         opts \\ []
       ) do
    parent_context = extract_parent_context(parent_job_id)

    enriched_goal =
      if parent_context != "" do
        "#{goal}\n\n## Context from previous steps:\n#{parent_context}"
      else
        goal
      end

    channel = ContextBuffer.get_job_meta(parent_job_id)[:channel]
    provision = Crane.Delegation.Authority.provision_child(parent_job_id, delegate_actor)

    if provision.completed_effects != [] do
      EventLog.append(
        "job:#{parent_job_id}",
        "delegation_effect_lineage",
        %{
          delegate_actor: delegate_actor,
          child_depth: provision.depth,
          provenance: provision.effect_provenance,
          tools:
            provision.completed_effects
            |> Enum.map(&(&1[:tool] || &1["tool"]))
            |> Enum.reject(&is_nil/1)
            |> Enum.uniq()
        },
        correlation_id: correlation_id
      )
    end

    payload =
      %{
        "goal" => enriched_goal,
        "max_steps" => max_steps,
        "parent_job" => parent_job_id,
        "delegate_actor" => delegate_actor,
        "channel" => channel,
        "correlation_id" => correlation_id,
        "correlation_root" => cascade_root_for(parent_job_id),
        "delegation_depth" => provision.depth,
        "completed_effects" => provision.completed_effects,
        "root_goal" => root_goal,
        "capability" => work_key,
        "sub_goal" => original_goal,
        "work_tags" => Keyword.get(opts, :work_tags),
        "fanout_depth" => Keyword.get(opts, :fanout_depth, 0),
        "operator_store_scope" => store_scope
      }
      |> carry_instructions(parent_job_id, root_goal, channel)

    handler = Application.get_env(:crane, :delegate_sub_job_handler, Crane.Jobs.LlmReact)

    case JobQueue.enqueue("llm_react", payload,
           handler: handler,
           max_steps: max_steps,
           causation_id: causation_id,
           correlation_id: correlation_id
         ) do
      {:ok, sub_job_id} ->
        Logger.info("[delegate] sub-job #{sub_job_id} spawned for #{parent_job_id}")

        if store_scope do
          EventLog.append(
            "job:#{parent_job_id}",
            "operator_store_scope_granted",
            %{
              sub_job: sub_job_id,
              delegate_actor: delegate_actor,
              channel: channel
            },
            correlation_id: correlation_id
          )
        end

        note_spawn(original_goal, payload["correlation_root"], sub_job_id)

        if Keyword.get(opts, :wait, true) do
          result = wait_for_completion(sub_job_id)
          note_result_unless_parked(sub_job_id, result)
          result
        else
          {:started, sub_job_id}
        end

      {:error, reason} ->
        {:error, :execution, "failed to spawn sub-job: #{inspect(reason)}"}
    end
  end

  @doc false
  def operator_store_scope(parent_job_id, params, delegate_actor, correlation_id) do
    if Map.get(params, "operator_store_access") in [true, "true"] do
      meta = ContextBuffer.get_job_meta(parent_job_id)

      if Crane.DataStore.Access.operator_meta?(meta) do
        true
      else
        EventLog.append(
          "job:#{parent_job_id}",
          "operator_store_scope_refused",
          %{
            delegate_actor: delegate_actor,
            channel: meta && meta[:channel],
            reason: "the delegating job holds no operator store standing to pass on"
          },
          correlation_id: correlation_id
        )

        false
      end
    else
      false
    end
  end

  defp note_spawn(goal, root, sub_job_id) do
    Crane.CascadeLedger.record_spawn(goal, root, sub_job_id)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_result(sub_job_id, {:ok, %{completed: completed} = result}) do
    Crane.CascadeLedger.note_outcome(sub_job_id, completed == true, result[:result])
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_result(sub_job_id, {:error, _kind, msg}) do
    Crane.CascadeLedger.note_outcome(sub_job_id, false, msg)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_result(_sub_job_id, _), do: :ok

  defp correlation_id_for(job_id) do
    case safe_job_meta(job_id) do
      %{correlation_id: id} when is_binary(id) -> id
      _ -> "job:" <> job_id
    end
  end

  defp root_goal_for(job_id) do
    meta = safe_job_meta(job_id) || %{}

    case {meta[:root_goal], meta[:goal]} do
      {root, _} when is_binary(root) and root != "" -> root
      {_, goal} when is_binary(goal) and goal != "" -> goal
      _ -> nil
    end
  end

  defp safe_job_meta(job_id) do
    ContextBuffer.get_job_meta(job_id)
  rescue
    e ->
      Crane.FailSoft.record("delegate.safe_job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("delegate.safe_job_meta", {:exit, reason})
      %{}
  end

  @doc false
  def wait_for_completion(sub_job_id, opts \\ []) do
    wait_loop(sub_job_id, wait_budget_ms(opts), opts)
  end

  defp wait_budget_ms(opts) do
    if Keyword.get(opts, :join, false),
      do: min(@sub_job_timeout_ms, Application.get_env(:crane, :needs_join_max_wait_ms, 600_000)),
      else: @sub_job_timeout_ms
  end

  defp wait_loop(sub_job_id, remaining_ms, opts) when remaining_ms <= 0 do
    if Keyword.get(opts, :join, false) do
      Logger.warning(
        "[delegate] joined sibling #{sub_job_id} still running after the join wait cap"
      )

      {:ok,
       %{
         sub_job_id: sub_job_id,
         joined: true,
         completed: false,
         status: "partial",
         result:
           "joined in-flight job #{sub_job_id} is still running after #{div(wait_budget_ms(opts), 60_000)} min; " <>
             "its result reaches this request when it finishes. Do not start a duplicate: do what does not " <>
             "depend on it, and if nothing else remains end with status \"partial\" naming that job."
       }}
    else
      Logger.warning("[delegate] sub-job #{sub_job_id} timed out")
      {:error, :timeout, "sub-job timed out after #{@sub_job_timeout_ms}ms"}
    end
  end

  defp wait_loop(sub_job_id, remaining_ms, opts) do
    case Crane.StepBudget.status(sub_job_id) do
      {:error, :not_registered} ->
        extract_result(sub_job_id)

      %{halted: true} ->
        Crane.StepBudget.done(sub_job_id)
        extract_result(sub_job_id)

      _active ->
        join? = Keyword.get(opts, :join, false)

        cond do
          join? and not worker_alive?(sub_job_id) ->
            Logger.info(
              "[delegate] joined sibling #{sub_job_id} has no live worker — reading its result"
            )

            extract_result(sub_job_id)

          true ->
            case Keyword.get(opts, :on_park, :report) == :report && parked_state(sub_job_id) do
              %{} = parked ->
                parked_result(sub_job_id, parked)

              _ ->
                case Keyword.get(opts, :on_park, :report) == :report &&
                       petition_await_state(sub_job_id) do
                  %{} = awaiting ->
                    petition_await_result(sub_job_id, awaiting)

                  _ ->
                    :timer.sleep(2_000)
                    wait_loop(sub_job_id, remaining_ms - 2_000, opts)
                end
            end
        end
    end
  end

  defp worker_alive?(job_id) do
    case Application.get_env(:crane, :delegate_worker_alive_fn) do
      f when is_function(f, 1) ->
        f.(job_id)

      _ ->
        case Registry.lookup(Crane.JobRegistry, job_id) do
          [{pid, _} | _] -> Process.alive?(pid)
          _ -> false
        end
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp parked_state(job_id) do
    case safe_job_meta(job_id) do
      %{parked: %{} = parked} -> parked
      _ -> nil
    end
  end

  defp petition_await_state(job_id) do
    case safe_job_meta(job_id) do
      %{petition_await: %{pipelines: [_ | _]} = waiting} -> waiting
      _ -> nil
    end
  end

  defp petition_await_result(sub_job_id, waiting) do
    pipelines = Enum.join(waiting[:pipelines] || [], ", ")
    actions = (waiting[:actions] || []) |> Enum.filter(&is_binary/1) |> Enum.join(", ")

    {:ok,
     %{
       sub_job_id: sub_job_id,
       awaiting_vote: true,
       pipelines: waiting[:pipelines] || [],
       completed: false,
       status: "awaiting_vote",
       result:
         "sub-job #{sub_job_id} is PARKED awaiting a mandate vote on petition #{pipelines}" <>
           if(actions != "", do: " (for '#{actions}')", else: "") <>
           ": it kept its full working context and resumes on its own when the vote resolves.",
       note:
         "the sub-job did NOT end and needs nothing from you: the vote is someone else's to pass. " <>
           "Do what does not depend on it, then collect it with join_job_ids; do not start a duplicate. " <>
           "If your task no longer needs that permission, say so when you end (the plane releases the park)."
     }}
  end

  defp parked_result(sub_job_id, parked) do
    question = parked[:question] || "(question unavailable)"
    timeout_min = div(parked[:timeout_ms] || 600_000, 60_000)

    {:ok,
     %{
       sub_job_id: sub_job_id,
       needs_input: true,
       question: question,
       completed: false,
       status: "needs_input",
       result:
         "sub-job #{sub_job_id} is PARKED mid-task: it kept its full working context and needs " <>
           "one answer from you to continue — \"#{question}\"",
       note:
         "the sub-job did NOT end — it holds its progress and waits for your answer. Answer from " <>
           "what you know or from your own requester, then call delegate now with resume_job_id " <>
           "\"#{sub_job_id}\" and the answer as the goal: the SAME job continues in place, nothing " <>
           "restarts. If no answer arrives within ~#{timeout_min} min it ends with status \"blocked\" " <>
           "carrying its question. Do not guess a value on its behalf and do not start a duplicate sub-job."
     }}
  end

  defp resume_parked(parent_job_id, resume_job_id, answer) do
    cond do
      not lineage_member?(parent_job_id, resume_job_id) ->
        {:error, :schema,
         "job '#{resume_job_id}' was not delegated by this job or its lineage — only the " <>
           "requester lineage of a parked sub-job can resume it. If you hold the answer to " <>
           "someone else's question, put it in your own result for your requester."}

      parked_state(resume_job_id) == nil ->
        {:error, :schema,
         "job '#{resume_job_id}' is not parked. If it already ended, its result (and its question, " <>
           "if it asked one) was returned to the delegation that started it — delegate normally " <>
           "if work remains."}

      true ->
        do_resume(parent_job_id, resume_job_id, answer)
    end
  end

  defp do_resume(parent_job_id, resume_job_id, answer) do
    ContextBuffer.push(
      resume_job_id,
      "observation",
      %{
        ok: true,
        value: %{
          requester_answer: answer,
          from_job: parent_job_id,
          note:
            "your requester answered the question you parked on — continue from your prior " <>
              "work with this answer; do not re-ask it"
        }
      },
      %{step: nil, tool_name: "resume", failure_class: nil, recovered: false}
    )

    _ = ContextBuffer.get_job_meta(resume_job_id)

    EventLog.append(
      "job:#{parent_job_id}",
      "delegation_resumed",
      %{
        resumed_job: resume_job_id,
        answer_chars: String.length(answer)
      },
      correlation_id: correlation_id_for(parent_job_id)
    )

    case resume_worker(resume_job_id, parent_job_id, answer) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.info(
          "[delegate] resume of #{resume_job_id}: #{inspect(reason)} — waiting for its result anyway"
        )
    end

    result =
      wait_for_completion(resume_job_id)
      |> annotate_resumed(resume_job_id)

    note_result_unless_parked(resume_job_id, result)
    result
  end

  defp resume_worker(resume_job_id, parent_job_id, answer) do
    case Registry.lookup(Crane.JobRegistry, resume_job_id) do
      [{pid, _}] ->
        try do
          Crane.JobWorker.resume_parked(pid, %{
            from: parent_job_id,
            answer_chars: String.length(answer)
          })
        catch
          :exit, reason -> {:error, reason}
        end

      [] ->
        {:error, :not_running}
    end
  end

  defp annotate_resumed({:ok, result}, resume_job_id) when is_map(result) do
    note =
      "RESUMED: this is the SAME sub-job (#{resume_job_id}) continued in place with your answer — " <>
        "its earlier context was preserved, nothing restarted"

    {:ok,
     result
     |> Map.put(:resumed, true)
     |> Map.put(:join_job_ids, [resume_job_id])
     |> Map.put(:results, [%{sub_job_id: resume_job_id, status: child_status({:ok, result})}])
     |> Map.update(:note, note, &(&1 <> ". " <> note))}
  end

  defp annotate_resumed(other, _), do: other

  defp last_call_succeeded?(turns, done_turn) do
    case Map.fetch(done_turn.meta, :last_ok) do
      {:ok, v} ->
        v == true

      :error ->
        turns
        |> Enum.reverse()
        |> Enum.drop_while(&(&1 != done_turn))
        |> Enum.drop(1)
        |> Enum.find(fn t -> t.role == "observation" and Map.get(t.meta, :tool_name) != "done" end)
        |> case do
          %{content: %{ok: true}} -> true
          _ -> false
        end
    end
  end

  defp lineage_member?(parent_job_id, job_id) do
    is_binary(parent_job_id) and parent_job_id != job_id and
      parent_job_id in Crane.WorkRegistry.lineage_of(job_id)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp needs_input?({:ok, %{needs_input: true}}), do: true
  defp needs_input?(_), do: false

  defp note_result_unless_parked(sub_job_id, result) do
    unless needs_input?(result), do: note_result(sub_job_id, result)
    :ok
  end

  @doc false
  def extract_result(sub_job_id) do
    turns = ContextBuffer.get(sub_job_id)

    done_turn =
      turns
      |> Enum.reverse()
      |> Enum.find(fn t ->
        t.role == "observation" and Map.get(t.meta, :tool_name) == "done"
      end)

    last_success =
      turns
      |> Enum.reverse()
      |> Enum.find(fn t ->
        t.role == "observation" and
          match?(%{ok: true}, t.content) and
          Map.get(t.meta, :tool_name) != "done" and
          not empty_value?(Map.get(t.content, :value))
      end)

    halt_reason =
      done_turn && Map.get(done_turn.meta, :actual_outcome) == "auto_done_repeat" &&
        (Map.get(done_turn.meta, :auto_done_reason) || :halted)

    halted_on_success? =
      halt_reason in [:no_progress, :churn] and last_call_succeeded?(turns, done_turn)

    status =
      cond do
        halted_on_success? -> "partial"
        halt_reason -> "blocked"
        true -> done_turn && Map.get(done_turn.meta, :done_status)
      end

    honest_ending? =
      (halt_reason != false and halt_reason != nil) or
        (is_binary(status) and not Crane.Jobs.DoneStatus.claims_completion?(status))

    contradiction =
      case done_turn && Map.get(done_turn.meta, :report_verdict) do
        "contradicted" ->
          " Its report was CONTRADICTED by its own record (" <>
            Enum.join(Map.get(done_turn.meta, :report_evidence) || [], "; ") <>
            "): the stated block is not reliable — the denied capability succeeded there or was " <>
            "available and untried."

        _ ->
          ""
      end

    outstanding = outstanding_of(sub_job_id)
    outstanding_note = outstanding_sentence(outstanding)

    cond do
      done_turn && honest_ending? ->
        result_text = extract_done_result(done_turn) || "(no result text)"
        question = Needs.question_in(result_text)

        question_note =
          if question,
            do:
              " It NEEDS something from you: \"#{question}\" — answer it by delegating again with the " <>
                "answer in the goal, or carry the question to your own requester; do not guess a value.",
            else: ""

        failures = Crane.Jobs.ReportCheck.unrecovered_failures(turns)
        verdict = done_turn && Map.get(done_turn.meta, :report_verdict)

        record_note =
          case failures do
            [] ->
              ""

            fs ->
              " Its record: " <>
                (fs
                 |> Enum.take(3)
                 |> Enum.map_join("; ", fn %{tool: t, error: e} ->
                   "#{t} failed — #{String.slice(to_string(e), 0, 160)}"
                 end)) <>
                if(length(fs) > 3, do: "; and #{length(fs) - 3} more.", else: ".")
          end

        halted_tool =
          case Map.get(done_turn.meta, :auto_done_tool) do
            t when is_binary(t) -> " to '#{t}'"
            _ -> ""
          end

        {:ok,
         %{
           sub_job_id: sub_job_id,
           result:
             if(halted_on_success? and last_success,
               do: Map.get(last_success.content, :value),
               else: result_text
             ),
           completed: false,
           status: status,
           outstanding: outstanding,
           failures: failures,
           tries: Crane.Jobs.RecordHint.tries(turns),
           verdict: verdict,
           note:
             cond do
               halted_on_success? ->
                 "sub-job was ENDED BY THE RUNTIME (#{halt_reason}) after repeating one call#{halted_tool} " <>
                   "whose last run SUCCEEDED: the work that call does was done — nothing blocked it, it " <>
                   "only never said done. Its result here is that call's own output (the halt text is " <>
                   "under `halt`). Use it; verify any artefact it names with a read tool; and do NOT " <>
                   "delegate the same goal again — a repeat re-runs the same effects for the same output."

               halt_reason ->
                 "sub-job was ENDED BY THE RUNTIME (#{halt_reason}), not by its own report: its result says " <>
                   "where it stopped and what is there. Do not present this as completed work and do not " <>
                   "start it again unchanged."

               true ->
                 "sub-job ended with status \"#{status}\": it reported that it did NOT complete " <>
                   "the goal — its result says what was and was not done. Do not present this " <>
                   "as completed work."
             end <> contradiction <> record_note <> outstanding_note <> question_note
         }
         |> drop_empty_tries()
         |> then(fn r -> if halt_reason, do: Map.put(r, :halt, result_text), else: r end)
         |> then(fn r -> if question, do: Map.put(r, :question, question), else: r end)}

      done_turn && contradiction != "" && not empty_value?(extract_done_result(done_turn)) ->
        {:ok,
         %{
           sub_job_id: sub_job_id,
           result: extract_done_result(done_turn),
           completed: false,
           status: status || Crane.Jobs.DoneStatus.unstated(),
           note: "sub-job called done, but" <> contradiction
         }}

      done_turn && not empty_value?(extract_done_result(done_turn)) ->
        record = Crane.Jobs.ReportCheck.effects(turns)
        evidence = claim_evidence(sub_job_id)

        base =
          %{
            sub_job_id: sub_job_id,
            result: extract_done_result(done_turn),
            completed: true,
            status: status || Crane.Jobs.DoneStatus.unstated(),
            record: record,
            evidence: evidence,
            outstanding: outstanding,
            tries: Crane.Jobs.RecordHint.tries(turns),
            verdict: Map.get(done_turn.meta, :report_verdict)
          }
          |> drop_empty_tries()

        case {evidence, outstanding_note} do
          {"none", _} ->
            {:ok,
             Map.put(
               base,
               :note,
               "sub-job reported completion, but no verification tool confirmed it. Its mechanical record: " <>
                 if(record == [],
                   do: "no effect-bearing call succeeded",
                   else: Enum.join(record, "; ")
                 ) <>
                 ". Treat the words as a claim and the record as the fact." <> outstanding_note
             )}

          {_, note} when note != "" ->
            {:ok, Map.put(base, :note, "sub-job reported completion." <> note)}

          _ ->
            {:ok, base}
        end

      last_success ->
        value = Map.get(last_success.content, :value, "partial result")

        {:ok,
         %{
           sub_job_id: sub_job_id,
           result: value,
           completed: false,
           note:
             "sub-job ended without a done signal; this is the last tool " <>
               "observation, not a confirmed completion — verify before using"
         }}

      done_turn ->
        {:ok,
         %{sub_job_id: sub_job_id, result: "completed (no detailed result)", completed: true}}

      true ->
        {:error, :execution, "sub-job #{sub_job_id} produced no results"}
    end
  end

  defp drop_empty_tries(%{tries: []} = r), do: Map.delete(r, :tries)
  defp drop_empty_tries(r), do: r

  defp outstanding_of(sub_job_id) do
    meta = safe_job_meta(sub_job_id)
    root = Crane.Jobs.Obligations.root_for(meta, sub_job_id)

    root
    |> Crane.Jobs.Obligations.outstanding_for(sub_job_id)
    |> Enum.map(
      &Map.take(&1, [
        :handle,
        :tool,
        :status,
        :opened_by,
        :opened_step,
        :opened_at,
        :artefacts,
        :delivered,
        :instructions
      ])
    )
  rescue
    e ->
      Crane.FailSoft.record("delegate.outstanding_of", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("delegate.outstanding_of", {:exit, reason})
      []
  end

  defp outstanding_sentence([]), do: ""

  defp outstanding_sentence(entries) do
    lines = Crane.Jobs.Obligations.render_outstanding(entries)

    " It left #{length(entries)} operation(s) unaccounted for — " <>
      Enum.join(lines, "; ") <>
      " — poll the pending ones and deliver what finished before reporting this work done; " <>
      "the goal is not met while any of them is outstanding."
  rescue
    e ->
      Crane.FailSoft.record("delegate.outstanding_sentence", e)
      ""
  end

  defp extract_done_result(%{content: %{ok: true, value: %{"result" => r}}}), do: r
  defp extract_done_result(%{content: %{ok: true, value: %{result: r}}}), do: r
  defp extract_done_result(%{content: %{ok: true, value: v}}), do: v
  defp extract_done_result(_), do: nil

  defp claim_evidence(sub_job_id) do
    case ContextBuffer.get_job_meta(sub_job_id) do
      %{verification: %{evidence: :fresh}} -> "fresh"
      %{verification: %{evidence: :none}} -> "none"
      %{verification: %{evidence: "fresh"}} -> "fresh"
      %{verification: %{evidence: "none"}} -> "none"
      _ -> "unknown"
    end
  rescue
    _ -> "unknown"
  catch
    :exit, _ -> "unknown"
  end

  defp empty_value?(nil), do: true
  defp empty_value?(v) when is_map(v) and map_size(v) == 0, do: true
  defp empty_value?(""), do: true
  defp empty_value?(_), do: false
end
