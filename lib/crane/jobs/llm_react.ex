# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.LlmReact do
  @moduledoc """
  Runs one step of a job's reasoning loop: a model call, then tool calls routed through the
  permission gate, followed by checks on the final result. On the first step it registers the
  job with the context buffer, refuses callers on an uncharacterized channel, logs the ask and
  bound roles, inherits open obligations, and seeds the context with a plan and retrieved
  principles and similar material. Tool calls are subject to a gate decision, repeat and loop
  guards, and a recovery budget. Final reports are checked for evidence, numbers, and
  verdicts, and may be parked, reworked, or finished from saved state when a park expires.
  """

  alias Crane.{
    ContextBuffer,
    ToolRunner,
    LlmAdapter,
    LlmPrompt,
    ExpertiseDirectoryServer,
    EventLog,
    ResponsePreset,
    TrajectoryExtractor,
    ContextIndex,
    EmbeddingServer
  }

  alias Crane.Improvement.GapDetector
  alias Crane.Context.Envelope

  alias Crane.Jobs.{
    DoneStatus,
    Evidence,
    NameRetry,
    NumberProvenance,
    PathRetry,
    RepeatGuard,
    ReportCheck,
    VerificationGate
  }

  require Logger

  @default_budget %{retries: 3, replannings: 1, escalations: 1}
  @default_model "local"
  @default_timeout_ms 600_000
  @tool_usage_stream "improvement:tool_usage"
  @tool_failure_stream "improvement:tool_failures"
  @same_tool_warn_every 3

  def handle_step(job_id, raw_payload) do
    payload = normalize_payload(raw_payload)

    cond do
      payload.park_expired and is_map(payload.park_state) ->
        finish_from_park(job_id, payload)

      payload.step == 1 and Crane.Permissions.ChannelPolicy.uncharacterized?(payload.channel) ->
        refuse_uncharacterized_channel(job_id, payload)

      true ->
        handle_step_checked(job_id, payload)
    end
  end

  defp refuse_uncharacterized_channel(job_id, payload) do
    Crane.Permissions.Characterization.sighting(payload.channel, %{
      site: :llm_react,
      principal: payload[:actor_id],
      job: job_id
    })

    Logger.warning(
      "[llm_react] #{job_id} refused: channel #{inspect(payload.channel)} is not a characterized caller identity"
    )

    EventLog.append("job:#{job_id}", "channel_uncharacterized", %{
      channel: payload.channel,
      actor_id: payload[:actor_id]
    })

    {:done,
     %{
       job_id: job_id,
       steps: 0,
       refused: :uncharacterized_channel,
       result:
         "refused: channel #{inspect(payload.channel)} is not a characterized caller identity " <>
           "(zero trust). It has been recorded for review; nothing runs until it is characterized " <>
           "in Crane.Permissions.ChannelPolicy."
     }}
  end

  @spec ask_event(String.t(), map()) :: map()
  def ask_event(job_id, payload) when is_binary(job_id) and is_map(payload) do
    goal = payload[:goal]
    stamp = Crane.Context.Provenance.stamp(job_id)

    %{
      goal: goal,
      goal_chars: if(is_binary(goal), do: String.length(goal), else: 0),
      actor_id: payload[:actor_id],
      channel: stamp.channel || (payload[:channel] && to_string(payload[:channel])),
      conversation_id: stamp.conversation_id,
      scope: stamp.scope,
      dialogue: payload[:dialogue] == true,
      parent_job: payload[:parent_job],
      delegation_depth: payload[:delegation_depth],
      max_steps: payload[:max_steps]
    }
  end

  defp record_ask(job_id, payload) do
    EventLog.append("job:#{job_id}", "job_asked", ask_event(job_id, payload))
    record_roles(job_id, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp record_roles(_job_id, %{roles: []}), do: :ok

  defp record_roles(job_id, %{roles: roles} = payload) when is_list(roles) do
    %{bound: bound, stubs: stubs, missing: missing} =
      Crane.ActorRole.bind(
        Crane.ExpertiseDirectoryServer.actors_root(),
        payload[:actor_id],
        roles
      )

    EventLog.append("job:#{job_id}", "role_bound", %{
      actor_id: payload[:actor_id],
      requested: roles,
      bound: Enum.map(bound, &%{name: &1.name, source: &1.source}),
      stubs: stubs,
      missing: missing
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp record_roles(_job_id, _payload), do: :ok
  defp normalize_roles(names) when is_list(names), do: Enum.filter(names, &is_binary/1)
  defp normalize_roles(name) when is_binary(name), do: [name]
  defp normalize_roles(_), do: []

  defp handle_step_checked(job_id, payload) do
    step = payload.step
    max_steps = payload.max_steps
    budget = payload.recovery_budget
    goal = payload.goal
    payload = expire_fork_depth_grace(job_id, payload, step)

    if step == 1 do
      ContextBuffer.register_job(job_id, %{
        goal: goal,
        actor_id: payload[:actor_id],
        channel: payload.channel,
        max_steps: max_steps,
        step: step,
        correlation_id: payload.correlation_id,
        priority: Crane.CostLedger.classify_priority(payload.channel),
        role: get_in(payload, [:attribution, :role]),
        orchestrator_initiative: payload.orchestrator_initiative,
        orchestrator_sub_goal: payload.orchestrator_sub_goal,
        orchestrator_review: Map.get(payload, :orchestrator_review),
        plane_id: payload.plane_id,
        topic_id: payload.topic_id,
        trace_activation: Map.get(payload, :trace_activation),
        delegation_depth: payload.delegation_depth,
        fanout_depth: payload.fanout_depth,
        parent_job: payload.parent_job,
        fork_of:
          get_in(payload, [:phase_fork_meta, :origin_job_id]) ||
            get_in(payload, [:phase_fork_meta, "origin_job_id"]),
        fork_lineage: payload.fork_lineage,
        as_of: payload[:as_of],
        operator_store_scope: payload.operator_store_scope,
        completed_effects: payload.completed_effects,
        constraints: if(payload.constraints in [nil, %{}], do: nil, else: payload.constraints),
        root_goal: payload.root_goal,
        correlation_root: payload.correlation_root,
        conversation_id: payload.conversation_id,
        dialogue: payload.dialogue
      })

      record_ask(job_id, payload)

      case payload.open_obligations do
        [_ | _] = inherited ->
          root = Crane.Jobs.Obligations.root_for(payload, job_id)

          case Crane.Jobs.Obligations.inherit(root, job_id, inherited) do
            [] ->
              :ok

            es ->
              EventLog.append("job:#{job_id}", "obligations_inherited", %{
                root: root,
                handles: Enum.map(es, & &1.handle)
              })
          end

        _ ->
          :ok
      end

      if local_slots?() do
        case LlmAdapter.slot_restore() do
          :ok -> Logger.info("[llm_react] #{job_id} slot restored — prefix cache active")
          {:error, _} -> Logger.debug("[llm_react] #{job_id} no saved slot — cold start")
        end
      end

      ContextBuffer.push(job_id, "plan", budget_hint(max_steps, payload.dialogue), %{
        step: 0,
        tool_name: "planning",
        failure_class: nil,
        recovered: false
      })

      {principles, retrieval_meta} =
        call_reflexion_retrieval(goal,
          actor_id: payload[:actor_id],
          channel: payload.channel,
          scope: Crane.Context.Provenance.scope(job_id)
        )

      {principles, withheld} =
        if principles != [] and
             (reflexion_holdout?(job_id) or Envelope.withheld?("reflexion", job_id)),
           do: {[], principles},
           else: {principles, []}

      case principles do
        [] when withheld != [] ->
          Envelope.inject(job_id, reflexion_envelope(withheld, payload.channel), %{},
            withheld: true
          )

          EventLog.append(
            "job:#{job_id}",
            "reflexion_retrieval",
            Map.merge(
              %{
                active: true,
                injected: 0,
                holdout: true,
                would_inject: length(withheld),
                sources_withheld:
                  withheld |> Enum.map(& &1.principle_id) |> Enum.reject(&is_nil/1)
              },
              reflexion_event_meta(retrieval_meta)
            )
          )

        [] ->
          EventLog.append(
            "job:#{job_id}",
            "reflexion_retrieval",
            Map.merge(
              %{
                active:
                  not (Map.get(retrieval_meta, :warmup, false) or
                         Map.get(retrieval_meta, :disabled, false)),
                injected: 0
              },
              reflexion_event_meta(retrieval_meta)
            )
          )

        principles ->
          sources = principles |> Enum.map(& &1.principle_id) |> Enum.reject(&is_nil/1)
          source_jobs = principles |> Enum.map(& &1.source_job) |> Enum.reject(&is_nil/1)

          credited =
            if Envelope.mode("reflexion", job_id) in [:legacy, :framed],
              do:
                principles
                |> Enum.filter(&lesson_shown?/1)
                |> Enum.map(& &1.principle_id)
                |> Enum.reject(&is_nil/1),
              else: []

          case Envelope.inject(job_id, reflexion_envelope(principles, payload.channel), %{
                 principle_sources: credited
               }) do
            {:pushed, _} ->
              Enum.each(credited, &TrajectoryExtractor.record_use/1)

              EventLog.append(
                "job:#{job_id}",
                "reflexion_retrieval",
                Map.merge(
                  %{
                    active: true,
                    injected: length(principles),
                    sources: sources,
                    quoted_reports_withheld: Enum.count(principles, &(not lesson_shown?(&1))),
                    source_jobs: source_jobs,
                    similarities: Enum.map(principles, & &1.similarity)
                  },
                  reflexion_event_meta(retrieval_meta)
                )
              )

              Logger.info(
                "[llm_react] #{job_id} injected #{length(principles)} reflexion principles"
              )

            {:withheld, reason} ->
              EventLog.append(
                "job:#{job_id}",
                "reflexion_retrieval",
                Map.merge(
                  %{
                    active: true,
                    injected: 0,
                    withheld: reason,
                    would_inject: length(principles),
                    sources_withheld: sources
                  },
                  reflexion_event_meta(retrieval_meta)
                )
              )
          end
      end

      maybe_inject_priors(job_id, goal)
      maybe_inject_notebook(job_id, payload)
      maybe_inject_bulletin(job_id, payload)

      if payload.dependency_results && map_size(payload.dependency_results) > 0 do
        deps_text =
          "RESULTS FROM DEPENDENCY SUB-GOALS:\n" <>
            (payload.dependency_results
             |> Enum.map(fn {dep_id, result} -> "#{dep_id}: #{inspect(result)}" end)
             |> Enum.join("\n"))

        Envelope.inject(
          job_id,
          Envelope.new("dependency_results", deps_text,
            retrieval: :handoff,
            source: "the sub-goals this one depends on",
            about: :this_job,
            sources: payload.dependency_results |> Map.keys() |> Enum.map(&to_string/1)
          )
        )
      end

      Crane.Improvement.RoutinePrefetch.at_step_one(job_id, payload)
      Crane.Improvement.RequestHistory.at_step_one(job_id, payload)
      Crane.Experiment.Treatment.at_step_one(job_id, payload)

      if payload.fork_seed do
        Envelope.inject(
          job_id,
          Envelope.new("fork_seed", payload.fork_seed,
            retrieval: :handoff,
            source: "the dissent record this job was forked from",
            about: :this_job
          )
        )
      end

      if payload.initiative_context && map_size(payload.initiative_context) > 0 do
        sub_goals = Map.get(payload.initiative_context, "sub_goals", [])

        context_text =
          "THIS TASK IS PART OF A LARGER INITIATIVE. Sibling sub-goals:\n" <>
            (sub_goals
             |> Enum.map(fn s -> "#{s["id"]}: #{s["goal"]} (#{s["status"]})" end)
             |> Enum.join("\n"))

        Envelope.inject(
          job_id,
          Envelope.new("initiative_context", context_text,
            retrieval: :handoff,
            source: "the initiative this task belongs to",
            about: :this_job
          )
        )
      end

      if is_binary(payload.orchestrator_sub_goal) do
        Envelope.inject(
          job_id,
          Envelope.new("orchestrator_note", DoneStatus.orchestrator_note(),
            retrieval: :handoff,
            source: "the orchestrator that dispatched this sub-goal",
            about: :this_job
          )
        )
      end
    end

    if step > max_steps do
      save_slot_on_completion(job_id)
      verified = verify_completion(job_id, step, budget, payload, halted: true)
      ContextBuffer.snapshot(job_id)
      {:done, %{job_id: job_id, steps: step - 1, forced: true, verified: verified}}
    else
      maybe_inject_similar_context(
        job_id,
        step,
        similarity_goal(goal, payload.dialogue),
        payload.last_result
      )

      turns = ContextBuffer.get(job_id)

      tool_descriptions = fn backend ->
        ExpertiseDirectoryServer.describe_for_actor(payload.actor_id, payload.channel, backend,
          omit: denied_tool_names(payload),
          keep: called_tool_names(turns),
          job_id: job_id
        )
      end

      step_info = %{step: step, max_steps: max_steps, budget: budget}
      features = ResponsePreset.extract_features(turns, step_info)

      preset =
        ResponsePreset.predict(features)
        |> Map.put(:actor_id, payload[:actor_id] || payload["actor_id"])
        |> Map.put(:channel, payload[:channel] || payload["channel"])
        |> Map.put(:plane_id, payload[:plane_id])
        |> Map.put(:roles, payload[:roles] || [])
        |> Map.put(:root_goal, payload.root_goal)
        |> Map.put(:job_id, job_id)

      preset =
        case Crane.PhaseLive.prompt_line(job_id, payload) do
          nil -> preset
          line -> Map.update(preset, :hint, line, fn h -> String.trim("#{h}\n#{line}") end)
        end

      preset =
        case Crane.Governance.Perception.prompt_line(job_id, payload) do
          nil -> preset
          line -> Map.update(preset, :hint, line, fn h -> String.trim("#{h}\n#{line}") end)
        end

      preset =
        case Crane.Trace.Perception.observe(job_id, payload, step) do
          nil -> preset
          line -> Map.update(preset, :hint, line, fn h -> String.trim("#{h}\n#{line}") end)
        end

      preset =
        case Crane.Experiment.Treatment.hint_line(job_id) do
          nil -> preset
          line -> Map.update(preset, :hint, line, fn h -> String.trim("#{h}\n#{line}") end)
        end

      preset =
        case Crane.Jobs.InlineAnnotation.prompt_line() do
          nil -> preset
          line -> Map.update(preset, :hint, line, fn h -> String.trim("#{h}\n#{line}") end)
        end

      preset =
        case maybe_record_hint(job_id, turns, goal, payload, step) do
          nil -> preset
          line -> Map.update(preset, :hint, line, fn h -> String.trim("#{h}\n#{line}") end)
        end

      preset =
        case maybe_source_hint(job_id, goal, payload, step) do
          nil -> preset
          block -> Map.update(preset, :hint, block, fn h -> String.trim("#{h}\n#{block}") end)
        end

      record_step? = Crane.Routing.RecordStep.record_step?(turns)

      render = fn backend ->
        preset_for_backend =
          if backend == :remote and record_step?,
            do: Crane.Routing.RecordStep.add_room(preset),
            else: preset

        preset_for_backend =
          Map.put(preset_for_backend, :orchestrator, is_binary(payload.orchestrator_sub_goal))

        preset_for_backend =
          Map.put(
            preset_for_backend,
            :reviewer,
            is_binary(Map.get(payload, :orchestrator_review))
          )

        staged_tools = tool_descriptions.(backend)

        {messages, fit} =
          LlmPrompt.build_messages_fit(
            staged_tools,
            turns,
            goal,
            step_info,
            Map.put(preset_for_backend, :backend, backend)
          )

        history_fitted(job_id, step, backend, fit)
        catalog_folded(job_id, step, backend, staged_tools)
        messages
      end

      profile_shape = Crane.Routing.ProfileShape.for_step(payload, turns, original_message(goal))

      {explicit_profile, profile_shape} =
        Crane.Improvement.RoutineTier.step(job_id, payload, turns, step, profile_shape)

      draw_profile = Crane.Routing.Criticality.job_profile(job_id, explicit_profile, turns)
      teaching? = Crane.Routing.TeachingDraw.applies?(job_id, payload, original_message(goal))

      case call_llm(job_id, render, preset, payload.routing_profile, draw_profile,
             teaching_draw: teaching?,
             record_step: record_step?,
             profile_shape: profile_shape
           ) do
        {:ok, parsed} ->
          handle_parsed_action(job_id, parsed, payload, budget, step)

        {:error, failure_class, reason} ->
          handle_llm_failure(job_id, failure_class, reason, payload, budget, step)
      end
    end
  end

  @doc false
  def history_fitted(job_id, step, backend, fit, append \\ &EventLog.append/3)

  def history_fitted(_job_id, _step, _backend, nil, _append), do: :ok

  def history_fitted(job_id, step, backend, %{} = fit, append) do
    key = {job_id, step, backend}

    if Process.get(:crane_history_fitted_last) != key do
      Process.put(:crane_history_fitted_last, key)
      append.("job:#{job_id}", "history_fitted", Map.merge(fit, %{step: step, backend: backend}))
    end

    :ok
  rescue
    e ->
      Crane.FailSoft.record("llm_react.history_fitted", e)
      :ok
  end

  @doc false
  def catalog_folded(job_id, step, backend, tools, append \\ &EventLog.append/3)

  def catalog_folded(job_id, step, backend, tools, append) when is_list(tools) do
    case Crane.Discovery.Catalog.deferred_names(tools) do
      [] ->
        :ok

      folded ->
        key = {job_id, step, backend}

        if Process.get(:crane_catalog_folded_last) != key do
          Process.put(:crane_catalog_folded_last, key)

          append.("job:#{job_id}", "catalog_folded", %{
            step: step,
            backend: backend,
            folded: Enum.sort(folded),
            tools: length(tools),
            budget: Crane.Discovery.Catalog.budget(backend)
          })
        end

        :ok
    end
  rescue
    e ->
      Crane.FailSoft.record("llm_react.catalog_folded", e)
      :ok
  end

  def catalog_folded(_job_id, _step, _backend, _tools, _append), do: :ok

  @doc false
  def budget_hint(max_steps, true = _dialogue) do
    "PRIORITY INSTRUCTION — this is a message from a live chat conversation, not a " <>
      "task to plan. Answer it by calling the done tool: the \"result\" param is exactly " <>
      "and only what gets sent back to the sender, and your turn ends there. If you can " <>
      "answer from what you already know — including opinions, explanations, judgement " <>
      "calls and ordinary conversation — call done NOW, with no other tool call. Text " <>
      "produced by any other tool is DISCARDED and never delivered, so do NOT route your " <>
      "answer through llm_complete or any generation tool, do not call echo, do not " <>
      "acknowledge or narrate steps, and do not \"reflect\" or research yourself first.\n" <>
      "There is exactly ONE thing you must do before calling done. If your answer would " <>
      "tell the sender that you CANNOT do something — that some tool, capability or " <>
      "action is unavailable, missing, not permitted, or restricted on this channel — " <>
      "then you have not established that yet and you may not say it. Your tool catalog " <>
      "is STAGED: it does not list every tool that exists, so a tool's absence from it is " <>
      "NOT evidence of anything. Call find_capability with the SAME capability or tool " <>
      "name you are about to deny — a check of some other tool establishes nothing about " <>
      "this one; it is always available to you, and it is the only thing that distinguishes 'no " <>
      "such capability' from 'available' from 'denied on this channel'. Call done only " <>
      "after it answers, and report what it actually said about THAT capability. A tool " <>
      "that already succeeded in this job is not one you are blocked on: report what it did. " <>
      "If it reports the capability " <>
      "is denied here, do not retry it and do not delegate around it, because a sub-job " <>
      "inherits the same refusal. The one exception is a route that find_capability's answer " <>
      "itself names as resolving NOW: a go-to actor that holds standing permission for it, or " <>
      "a request_mandate petition whose sign-off is computed inside that same call. Take that " <>
      "route once before you answer. Otherwise say so plainly and stop — call done with " <>
      "status \"blocked\".\n" <>
      "Otherwise, use other tools only if the message explicitly asks for an action or " <>
      "for information you must look up — and even then, finish by calling done with the " <>
      "final answer as your very next step. NEVER report a result for a check you did not " <>
      "run, and never claim to have attempted a call you did not actually make. If the " <>
      "message includes a RUNTIME GROUND TRUTH or system-state block, answer from it " <>
      "verbatim — but it was computed when the message arrived: your own later tool " <>
      "result about the same file (a file_write that returned ok, a file_read) is newer " <>
      "and wins. BUDGET: #{max_steps} steps."
  end

  def budget_hint(max_steps, _dialogue) do
    "BUDGET: #{max_steps} steps is this job's ceiling — a safety stop against runaway loops, " <>
      "not a target and not a plan to pace: take the steps the task needs, and do not rush " <>
      "or skip a step to save budget. If you are waiting on an operation you started (one " <>
      "still running), call done with status \"partial\" naming its handle: this job " <>
      "then pauses and is resumed here, with your context intact, once it finishes."
  end

  @similarity_retrieval_limit 3

  @doc false
  def maybe_inject_similar_context(job_id, step, goal, last_result) do
    query_text = similarity_query_text(goal, last_result)

    case EmbeddingServer.embed_query(query_text) do
      {:ok, embedding} ->
        inject_similar_from_embedding(job_id, step, embedding)

      {:error, reason} ->
        Logger.debug(
          "[llm_react] #{job_id} step #{step}: similarity retrieval unavailable: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} step #{step}: similarity retrieval crashed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "[llm_react] #{job_id} step #{step}: similarity retrieval failed (non-fatal): #{inspect({kind, reason})}"
      )

      :ok
  end

  @doc false
  def inject_similar_from_embedding(job_id, step, embedding, opts \\ []) do
    search = Keyword.get(opts, :search_fn, &ContextIndex.search_similar/1)

    chunks =
      search.(embedding: embedding, limit: @similarity_retrieval_limit * 2)
      |> Enum.reject(&(&1.job_id == job_id))
      |> offerable_chunks(Crane.Context.Provenance.scope(job_id), opts)
      |> Enum.take(@similarity_retrieval_limit)

    if chunks != [] do
      push_similar_unless_repeated(job_id, step, similar_envelope(chunks, job_channel(job_id)))
    end

    :ok
  end

  @doc false
  def offerable_chunks(chunks, requester_scope, opts \\ []) do
    if Application.get_env(:crane, :similarity_scope_filter, true) do
      scope_fn = Keyword.get(opts, :scope_fn, &Crane.Context.Provenance.durable_scope/1)

      Enum.filter(chunks, fn c ->
        not is_binary(c.job_id) or
          Crane.Context.Provenance.offerable?(%{"scope" => scope_fn.(c.job_id)}, requester_scope)
      end)
    else
      chunks
    end
  end

  @doc false
  def push_similar_unless_repeated(job_id, step, text) when is_binary(text) do
    pointers =
      Regex.scan(~r/\(job ([\w-]+)\)([^\n]*)/, text)
      |> Enum.map(fn [_, id, rest] -> %{id: id, note: similar_ending(rest)} end)

    push_similar_unless_repeated(
      job_id,
      step,
      Envelope.new("similarity_retrieval", text,
        source: "the trajectory index",
        pointers: pointers
      )
    )
  end

  def push_similar_unless_repeated(job_id, step, %Envelope{} = env) do
    rendered = Envelope.render(env, Envelope.mode(env.seam, job_id))

    cond do
      is_binary(rendered) and rendered == last_similarity_text(job_id) ->
        Logger.debug(
          "[llm_react] #{job_id} step #{step}: similarity retrieval unchanged, not re-injected"
        )

        EventLog.append("job:#{job_id}", "context_repeated", repeated_event_payload(env, step))
        :repeated

      (is_nil(rendered) or Envelope.withheld?(env.seam, job_id)) and step > 1 ->
        :withheld

      true ->
        push_similar(job_id, step, env)
    end
  end

  @doc false
  def repeated_event_payload(%Envelope{} = env, step) do
    ids = env.pointers |> Enum.map(& &1[:id]) |> Enum.reject(&is_nil/1)
    %{seam: env.seam, step: step, sources: ids, pointers: length(ids)}
  end

  defp push_similar(job_id, step, env) do
    case Envelope.inject(job_id, env, %{step: step}) do
      {:withheld, _} ->
        :withheld

      {:pushed, _} ->
        push_similar_barrier(job_id)
    end
  end

  defp push_similar_barrier(job_id) do
    ContextBuffer.get_job_meta(job_id)
    :pushed
  end

  defp last_similarity_text(job_id) do
    job_id
    |> ContextBuffer.get()
    |> Enum.reverse()
    |> Enum.find_value(fn
      %{role: "plan", meta: %{tool_name: "similarity_retrieval"}, content: c} -> c
      _ -> nil
    end)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp reflexion_retrieval_fn do
    Application.get_env(:crane, :reflexion_retrieval_fn, fn goal, opts ->
      try do
        Crane.Reflexion.Retrieval.retrieve(goal, opts)
      rescue
        e ->
          Logger.warning(
            "[llm_react] reflexion retrieval crashed (non-fatal): #{Exception.message(e)}"
          )

          {[],
           %{
             semantic: false,
             coverage: {0, 0},
             eligible: 0,
             candidates: 0,
             warmup: false,
             error: Exception.message(e)
           }}
      catch
        kind, reason ->
          Logger.warning(
            "[llm_react] reflexion retrieval failed (non-fatal): #{inspect({kind, reason})}"
          )

          {[],
           %{
             semantic: false,
             coverage: {0, 0},
             eligible: 0,
             candidates: 0,
             warmup: false,
             error: inspect({kind, reason})
           }}
      end
    end)
  end

  defp reflexion_event_meta(meta) do
    {covered, total} = Map.get(meta, :coverage, {0, 0})

    %{
      semantic: Map.get(meta, :semantic, false),
      coverage: [covered, total],
      eligible: Map.get(meta, :eligible, 0),
      candidates: Map.get(meta, :candidates, 0),
      unreachable_dropped: Map.get(meta, :unreachable_dropped, 0),
      probe_dropped: Map.get(meta, :probe_dropped, 0),
      own_candidates: Map.get(meta, :own_candidates, 0),
      query_chars: Map.get(meta, :query_chars, 0)
    }
  end

  defp call_reflexion_retrieval(goal, opts) do
    if Crane.Lessons.enabled?() do
      case reflexion_retrieval_fn() do
        f when is_function(f, 2) -> f.(goal, opts)
        f when is_function(f, 1) -> f.(goal)
      end
    else
      {[], %{disabled: true}}
    end
  end

  @doc false
  def maybe_inject_priors(job_id, goal) do
    if Crane.Priors.enabled?() and is_binary(goal) do
      retrieve = Application.get_env(:crane, :priors_retrieval_fn, &Crane.Priors.relevant/1)
      {selected, meta} = retrieve.(goal)

      shown =
        case Crane.Priors.envelope(selected) do
          nil ->
            :nothing

          env ->
            rendered =
              for s <- selected, String.contains?(env.body, s.prior["id"]), do: s.prior["id"]

            Envelope.inject(job_id, env, %{prior_sources: rendered}) |> elem(0)
        end

      EventLog.append("job:#{job_id}", "priors_retrieval", %{
        considered: meta[:considered] || 0,
        semantic: meta[:semantic] == true,
        coverage: meta |> Map.get(:coverage, {0, 0}) |> Tuple.to_list(),
        shown: shown,
        selected:
          Enum.map(selected, fn s ->
            %{id: s.prior["id"], matched_on: s.matched_on, score: s.score, anchor: s.anchor}
          end)
      })
    end

    :ok
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} priors injection crashed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "[llm_react] #{job_id} priors injection failed (non-fatal): #{inspect({kind, reason})}"
      )

      :ok
  end

  @doc false
  def maybe_inject_notebook(job_id, payload) do
    actor_id = payload[:actor_id] || payload["actor_id"]
    channel = payload[:channel] || payload["channel"]
    goal = payload[:goal] || payload["goal"] || ""

    if is_binary(actor_id) and actor_id != "" do
      tool_ok = not Crane.Permissions.channel_denied?(channel, "notebook")

      case Crane.ActorNotebook.block(actor_id, goal, tool_available: tool_ok, seed: job_id) do
        {block, stats} when is_binary(block) ->
          env =
            Envelope.new("notebook", block,
              source: "this actor's own notebook (#{actor_id})",
              about: :this_actor,
              sources: Map.get(stats, :shown, []),
              pointers: notebook_pointers(block, tool_ok)
            )

          case Envelope.inject(job_id, env) do
            {:pushed, _} ->
              EventLog.append(
                "job:#{job_id}",
                "notebook_injected",
                Map.put(stats, :tool_available, tool_ok)
              )

              Logger.info(
                "[llm_react] #{job_id} injected notebook for #{actor_id} (#{stats.chars} chars)"
              )

            _ ->
              :ok
          end

          :ok

        _ ->
          :ok
      end
    else
      :ok
    end
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} notebook injection crashed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "[llm_react] #{job_id} notebook injection failed (non-fatal): #{inspect({kind, reason})}"
      )

      :ok
  end

  @doc false
  def maybe_inject_bulletin(job_id, payload) do
    actor_id = payload[:actor_id] || payload["actor_id"]
    channel = payload[:channel] || payload["channel"]

    if is_binary(actor_id) and actor_id != "" do
      tool_ok = not Crane.Permissions.channel_denied?(channel, "bulletin")
      counterpart = Crane.ActorBulletin.counterpart_for(payload)

      case Crane.ActorBulletin.block(actor_id, tool_available: tool_ok, counterpart: counterpart) do
        {block, stats} when is_binary(block) ->
          env =
            Envelope.new("bulletin", block,
              retrieval: :handoff,
              source: "this actor's bulletin board (#{actor_id})",
              about: :this_actor
            )

          case Envelope.inject(job_id, env) do
            {:pushed, _} ->
              EventLog.append(
                "job:#{job_id}",
                "bulletin_injected",
                Map.put(stats, :tool_available, tool_ok)
              )

              Logger.info(
                "[llm_react] #{job_id} injected bulletin for #{actor_id} (#{stats.chars} chars)"
              )

            _ ->
              :ok
          end

          :ok

        _ ->
          :ok
      end
    else
      :ok
    end
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} bulletin injection crashed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.warning(
        "[llm_react] #{job_id} bulletin injection failed (non-fatal): #{inspect({kind, reason})}"
      )

      :ok
  end

  @doc false
  def similarity_goal(goal, true = _dialogue) when is_binary(goal) do
    case Crane.Channels.Intake.original_message(goal) do
      "" -> goal
      message -> message
    end
  end

  def similarity_goal(goal, _dialogue), do: goal

  @doc false
  @similarity_query_goal_chars 1_400

  def similarity_query_goal_chars, do: @similarity_query_goal_chars

  def similarity_query_text(goal, nil), do: similarity_query_goal(goal)

  def similarity_query_text(goal, last_result) do
    similarity_query_goal(goal) <>
      " | recent result: " <> String.slice(inspect(last_result), 0, 300)
  end

  defp similarity_query_goal(goal) when is_binary(goal) do
    goal |> Crane.Literal.operative() |> String.slice(0, @similarity_query_goal_chars)
  end

  defp similarity_query_goal(_), do: ""

  defp read_with(channel, tool, text) do
    if Crane.Permissions.channel_denied?(channel, tool), do: nil, else: text
  rescue
    _ -> nil
  end

  @spec lesson_shown?(map()) :: boolean()
  def lesson_shown?(principle) when is_map(principle) do
    Application.get_env(:crane, :reflexion_quoted_reports, :pointer) == :show or
      not TrajectoryExtractor.quotes_report?(principle[:principle])
  end

  defp lesson_tags(p) do
    case p[:tags] do
      tags when is_binary(tags) and tags != "" -> " " <> tags
      _ -> ""
    end
  end

  defp lesson_line(p, i, channel) do
    if lesson_shown?(p) do
      "#{i}. #{p.principle}#{lesson_tags(p)}"
    else
      src = if is_binary(p[:source_job]), do: p.source_job, else: "an earlier job"

      how =
        case is_binary(p[:source_job]) &&
               read_with(channel, "job_record", "job_record action=get job_id=#{p.source_job}") do
          text when is_binary(text) -> " · read with: #{text}"
          _ -> ""
        end

      "#{i}. [an earlier job's own report — withheld: it is that job's unverified conclusion, not evidence about this one. " <>
        "#{src} · ended: #{p[:outcome] || "?"}#{how}]#{lesson_tags(p)}"
    end
  end

  @doc false
  def reflexion_envelope(principles, channel \\ nil) do
    lessons =
      "LESSONS FROM PRIOR JOBS (similar tasks):\n" <>
        (principles
         |> Enum.with_index(1)
         |> Enum.map(fn {p, i} -> lesson_line(p, i, channel) end)
         |> Enum.join("\n"))

    Envelope.new("reflexion", lessons,
      source: "the shared lesson store",
      sources: principles |> Enum.map(& &1[:principle_id]) |> Enum.reject(&is_nil/1),
      pointers:
        principles
        |> Enum.filter(&is_binary(&1[:source_job]))
        |> Enum.map(fn p ->
          %{
            id: p.source_job,
            at: date_of(p[:extracted_at]),
            ended: p[:outcome],
            read_with:
              read_with(channel, "job_record", "job_record action=get job_id=#{p.source_job}")
          }
        end)
    )
  end

  @doc false
  def similar_envelope(chunks, channel \\ nil) do
    Envelope.new("similarity_retrieval", format_similar_chunks(chunks),
      source: "the trajectory index",
      sources: chunks |> Enum.map(& &1.job_id) |> Enum.filter(&is_binary/1) |> Enum.uniq(),
      pointers:
        chunks
        |> Enum.filter(&is_binary(&1.job_id))
        |> Enum.map(fn c ->
          %{
            id: c.job_id,
            note: similar_ending(c.summary),
            read_with:
              read_with(channel, "job_record", "job_record action=get job_id=#{c.job_id}")
          }
        end)
    )
  end

  defp job_channel(job_id) do
    ContextBuffer.get_job_meta(job_id)[:channel]
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp similar_ending(summary) when is_binary(summary) do
    case Regex.run(~r/;\s*(failures=[\w,]+|clean)\s*$/, summary) do
      [_, x] -> x
      _ -> nil
    end
  end

  defp similar_ending(_), do: nil
  @doc false
  def notebook_pointers(block, tool_ok) when is_binary(block) do
    Regex.scan(~r/^- (nb-[0-9a-f]+) \[([^\]]+)\]/m, block)
    |> Enum.map(fn [_, id, prov] ->
      %{id: id, at: prov, read_with: tool_ok && "notebook action=read id=#{id}"}
    end)
  end

  defp date_of(<<d::binary-size(10), _::binary>>), do: d
  defp date_of(_), do: nil

  @doc false
  def format_similar_chunks(chunks) do
    "SIMILAR PAST TRAJECTORIES:\n" <>
      (chunks
       |> Enum.with_index(1)
       |> Enum.map(fn {c, i} ->
         sim = Float.round(c.similarity * 1.0, 2)
         "#{i}. [similarity #{sim}] (job #{c.job_id}) #{c.summary}"
       end)
       |> Enum.join("\n"))
  end

  @doc false
  def call_llm(
        job_id,
        prompt,
        preset,
        routing_profile \\ nil,
        draw_profile \\ :inherit,
        draw_opts \\ []
      ) do
    draw_profile = if draw_profile == :inherit, do: routing_profile, else: draw_profile
    teaching? = Keyword.get(draw_opts, :teaching_draw, false) == true
    record_step? = Keyword.get(draw_opts, :record_step, false) == true
    shape = Keyword.get(draw_opts, :profile_shape)

    decide_opts = [
      job_id: job_id,
      prompt_tokens: fn -> LlmPrompt.estimate_tokens(render_for(prompt, :remote)) end
    ]

    case Crane.Routing.decide(:planner, routing_profile, decide_opts) do
      {:local, model_name} ->
        case call_local_llm(job_id, render_for(prompt, :local), preset, model_name) do
          {:error, :timeout, reason} = err ->
            degrade_local_to_remote(
              job_id,
              prompt,
              preset,
              draw_profile,
              reason,
              err,
              teaching?,
              record_step?,
              shape
            )

          ok ->
            ok
        end

      {:remote, profile_id, _anchor_model} ->
        case call_steered_llm(
               job_id,
               render_for(prompt, :remote),
               preset,
               profile_id,
               draw_profile,
               teaching?,
               record_step?,
               shape
             ) do
          {:error, _fc, reason} = err ->
            if Crane.Routing.degrades?() do
              Logger.warning(
                "[llm_react] #{job_id} remote deliberation failed (#{inspect(reason)}) — falling back to local"
              )

              call_local_llm(
                job_id,
                render_for(prompt, :local),
                preset,
                @default_model,
                _fallback? = true
              )
            else
              err
            end

          ok ->
            ok
        end

      {:error, :no_provider_configured} ->
        {:error, :execution, Crane.Tools.VendorModel.no_provider_message()}

      {:error, reason} ->
        {:error, :execution, "no LLM backend available (routing: #{inspect(reason)})"}
    end
  end

  defp call_steered_llm(
         job_id,
         prompt,
         preset,
         profile_id,
         draw_profile,
         teaching?,
         record_step?,
         shape
       ) do
    case Crane.Vendor.ProfileGrant.steer(job_id, profile_id, shape) do
      {:steered, steered} ->
        case call_remote_llm(
               job_id,
               prompt,
               preset,
               steered,
               draw_profile,
               teaching?,
               record_step?,
               shape
             ) do
          {:error, _fc, reason} ->
            Crane.Vendor.ProfileGrant.note_fallback(job_id, steered, profile_id, reason)

            call_remote_llm(
              job_id,
              prompt,
              preset,
              profile_id,
              draw_profile,
              teaching?,
              record_step?,
              shape
            )

          ok ->
            ok
        end

      :unchanged ->
        call_remote_llm(
          job_id,
          prompt,
          preset,
          profile_id,
          draw_profile,
          teaching?,
          record_step?,
          shape
        )
    end
  end

  defp degrade_local_to_remote(
         job_id,
         prompt,
         preset,
         routing_profile,
         reason,
         err,
         teaching?,
         record_step?,
         shape
       ) do
    with :both <- Crane.Routing.effective_mode(),
         %{remote: {:ok, profile_id, _}} <- Crane.Routing.availability() do
      Logger.warning(
        "[llm_react] #{job_id} local deliberation failed (#{inspect(reason)}) — moving to remote (:both)"
      )

      Crane.Routing.Allocation.remember(job_id, :remote)

      call_steered_llm(
        job_id,
        render_for(prompt, :remote),
        preset,
        profile_id,
        routing_profile,
        teaching?,
        record_step?,
        shape
      )
    else
      _ -> err
    end
  end

  defp render_for(prompt, _backend) when is_binary(prompt), do: prompt
  defp render_for(render, backend) when is_function(render, 1), do: render.(backend)

  defp call_remote_llm(
         job_id,
         prompt,
         preset,
         profile_id,
         routing_profile,
         teaching?,
         record_step?,
         shape \\ nil
       ) do
    task_type = preset_to_task_type(preset.pattern)

    model_params =
      Crane.ModelProfile.params_for(@default_model, task_type)
      |> apply_plane_params(job_id, preset, remote: true)

    messages = if is_list(prompt), do: prompt, else: [%{role: "user", content: prompt}]

    result =
      Crane.Tools.VendorModel.chat_metered(job_id, profile_id, messages, %{
        max_tokens: Application.get_env(:crane, :routing_remote_max_tokens, 4_096),
        temperature: Map.get(model_params, :temperature, 0.3),
        routing_profile: routing_profile,
        escalation_response_format: action_format(profile_id),
        teaching_draw: teaching?,
        record_step: record_step?,
        profile_shape: shape,
        call_class: :planner
      })

    case result do
      {:ok, %{content: content, tokens: tokens, model: model} = res} ->
        EventLog.append(
          "job:#{job_id}",
          "preset_monitor",
          %{
            pattern: preset.pattern,
            predicted_max: preset.max_tokens,
            actual_tokens: tokens,
            confidence: preset.confidence,
            hit_limit: tokens >= preset.max_tokens,
            remote: true,
            profile: profile_id,
            model: model,
            key_order: LlmPrompt.Parser.key_order(content),
            candidates: LlmPrompt.Parser.candidates(content)
          }
          |> Map.merge(if record_step?, do: %{record_step: true}, else: %{})
          |> Map.merge(if shape == "code_reading", do: %{code_reading: true}, else: %{})
        )

        case LlmPrompt.Parser.parse(content, %{job_id: job_id, model: model, profile: profile_id}) do
          {:ok, parsed} ->
            {:ok, parsed}

          {:error, :malformed_output, reason} ->
            {:error, :malformed_output, reason <> cut_off_note(res)}
        end

      {:error, fc, reason} ->
        {:error, fc, "remote deliberation via profile #{profile_id} failed: #{inspect(reason)}"}
    end
  end

  @doc false
  def cut_off_note(%{finish_reason: "length"} = res) do
    limit =
      case Map.get(res, :max_tokens) || Map.get(res, :tokens) do
        n when is_integer(n) -> " (#{n} tokens)"
        _ -> ""
      end

    if reasoning_exhausted?(res) do
      " The model's output limit#{limit} was used up by its REASONING before it wrote any action: " <>
        "no tool call was written, so nothing was malformed and nothing ran. Decide only the next " <>
        "step this turn, not the whole job. If the step needs a long text (a file, an answer), " <>
        "write it in the action itself instead of drafting it first, and leave counting or " <>
        "arithmetic to a tool."
    else
      " The reply was CUT OFF at the model's output limit" <>
        limit <>
        " before it ended: it was too long for one step, not malformed. Do not send it again whole. " <>
        "Split the work: write a long file in several smaller pieces (a first file_write or code_act " <>
        "block, then append), or do one part per step."
    end
  end

  def cut_off_note(_), do: ""

  defp reasoning_exhausted?(%{tokens: t, reasoning_tokens: r})
       when is_integer(t) and is_integer(r),
       do: t - r < 16

  defp reasoning_exhausted?(_), do: false

  defp action_format(profile_id) do
    Crane.RoutedCompletion.response_format_for(profile_id, %{
      json_schema: LlmPrompt.Parser.action_schema(),
      schema_name: "planner_action"
    })
  end

  defp call_local_llm(job_id, prompt, preset, model_name, fallback? \\ false) do
    task_type = preset_to_task_type(preset.pattern)

    model_params =
      Crane.ModelProfile.params_for(model_name, task_type)
      |> apply_plane_params(job_id, preset, remote: false)

    conn = Crane.ModelProfile.connection(model_name)
    requested_max_tokens = Map.get(model_params, :max_tokens, preset.max_tokens)
    prompt_tokens = LlmPrompt.estimate_tokens(prompt)

    capped_max_tokens =
      Crane.ModelProfile.cap_max_tokens(model_name, prompt_tokens, requested_max_tokens)

    llm_opts = %{
      max_tokens: capped_max_tokens,
      temperature: Map.get(model_params, :temperature, 0.3),
      thinking_budget: Map.get(model_params, :thinking_budget, 10),
      timeout_ms: @default_timeout_ms,
      host: conn.host,
      port: conn.port,
      model: model_name
    }

    llm_opts =
      if Crane.PhaseShadow.grammar_enabled?() do
        Map.put(llm_opts, :grammar, Crane.PhaseShadow.tool_call_grammar())
      else
        llm_opts
      end

    result =
      if is_list(prompt) do
        LlmAdapter.chat_complete(job_id, prompt, llm_opts)
      else
        LlmAdapter.complete(job_id, prompt, llm_opts)
      end

    case result do
      {:ok, %{content: content} = resp} ->
        actual_tokens = Map.get(resp, :tokens_predicted)

        EventLog.append("job:#{job_id}", "preset_monitor", %{
          pattern: preset.pattern,
          predicted_max: preset.max_tokens,
          actual_tokens: actual_tokens,
          confidence: preset.confidence,
          hit_limit: if(is_integer(actual_tokens), do: actual_tokens >= preset.max_tokens),
          remote: false,
          model: model_name,
          fallback: fallback?,
          key_order: LlmPrompt.Parser.key_order(content),
          candidates: LlmPrompt.Parser.candidates(content)
        })

        case LlmPrompt.Parser.parse(content, %{job_id: job_id, model: model_name, profile: :local}) do
          {:ok, parsed} -> {:ok, parsed}
          {:error, :malformed_output, reason} -> {:error, :malformed_output, reason}
        end

      {:error, {:llm_budget, reason}} ->
        {:error, :execution, "LLM circuit breaker: #{inspect(reason)}"}

      {:error, {:httpc, {:failed_connect, _}}} ->
        {:error, :timeout, "llamacpp not reachable"}

      {:error, reason} ->
        {:error, :timeout, "LLM call failed: #{inspect(reason)}"}
    end
  end

  defp handle_parsed_action(
         job_id,
         %{tool: tool} = parsed,
         %{closing: %{} = closing} = payload,
         budget,
         step
       )
       when tool != "done" do
    halt_after_closing(job_id, parsed, payload, budget, step, closing)
  end

  defp handle_parsed_action(job_id, parsed, payload, budget, step) do
    parsed = correct_poll_handle(job_id, parsed, payload, step)

    current_call =
      {parsed.tool, RepeatGuard.call_key(repeat_key_module(parsed.tool), parsed.params)}

    is_repeat = payload.last_tool_call == current_call and parsed.tool != "done"
    policy = if is_repeat, do: repeat_policy(job_id, parsed), else: nil

    if is_repeat and RepeatGuard.halt?(Map.get(payload, :no_progress_count, 0), policy) do
      halt_no_progress(job_id, parsed.tool, payload, budget, step, policy)
    else
      do_handle_action(job_id, parsed, payload, budget, step, current_call, policy)
    end
  end

  defp repeat_key_module(tool) when is_binary(tool) do
    ExpertiseDirectoryServer.resolve_tool_module(tool)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp repeat_key_module(_tool), do: nil

  defp repeat_policy(job_id, parsed) do
    decl =
      case ExpertiseDirectoryServer.resolve_tool_module(parsed.tool) do
        nil ->
          nil

        module ->
          case Crane.Tool.Manifest.of(module) do
            %Crane.Tool.Manifest{repeat: repeat_decl} -> repeat_decl
            _ -> nil
          end
      end

    turns = if match?(%{kind: :poll}, decl), do: ContextBuffer.get(job_id), else: []
    RepeatGuard.policy(decl, parsed.params, turns, parsed.tool)
  rescue
    _ -> RepeatGuard.policy(nil, parsed.params, [], parsed.tool)
  catch
    :exit, _ -> RepeatGuard.policy(nil, parsed.params, [], parsed.tool)
  end

  defp halt_no_progress(job_id, tool_name, payload, budget, step, policy, last \\ []) do
    count = Map.get(payload, :no_progress_count, 0)
    reason = RepeatGuard.halt_reason(policy)
    result_text = RepeatGuard.halt_result_text(policy, tool_name, count, payload.last_result)

    if closing_turn_eligible?(payload, step, reason, last) do
      offer_closing_turn(
        job_id,
        tool_name,
        payload,
        step,
        policy,
        count,
        reason,
        result_text,
        last
      )
    else
      Logger.info(
        "[llm_react] #{job_id} step #{step}: #{reason} — #{count + 1} identical '#{tool_name}' " <>
          "calls with identical results, auto-completing"
      )

      halt_guard(
        job_id,
        tool_name,
        payload,
        budget,
        step,
        reason,
        result_text,
        "repeated identical call returned identical results",
        Map.merge(
          %{stalls: count, poll_corroborated: policy.corroborated, repeat_count: count + 1},
          last_fields(last)
        )
      )
    end
  end

  defp closing_turn_eligible?(payload, step, reason, last) do
    Application.get_env(:crane, :halt_closing_turn, true) and
      reason == :no_progress and
      is_nil(Map.get(payload, :closing)) and
      Keyword.get(last, :ok) == true and
      is_integer(payload.max_steps) and step + 1 < payload.max_steps
  end

  defp offer_closing_turn(
         job_id,
         tool_name,
         payload,
         step,
         policy,
         count,
         reason,
         result_text,
         last
       ) do
    turns =
      try do
        ContextBuffer.get(job_id)
      rescue
        e ->
          Crane.FailSoft.record("llm_react.offer_closing_turn", e)
          []
      catch
        :exit, reason ->
          Crane.FailSoft.record("llm_react.offer_closing_turn", {:exit, reason})
          []
      end

    held = RepeatGuard.held_lines(turns)
    text = RepeatGuard.closing_turn_text(tool_name, count, held)

    Logger.info(
      "[llm_react] #{job_id} step #{step}: #{reason} — #{count + 1} identical '#{tool_name}' " <>
        "calls with identical results; offering the closing turn (#{length(held)} results held)"
    )

    EventLog.append("job:#{job_id}", "closing_turn_offered", %{
      tool: tool_name,
      step: step,
      stalls: count,
      held: length(held),
      reason: reason
    })

    ContextBuffer.push(job_id, "plan", text, %{
      step: step,
      tool_name: "closing_turn",
      failure_class: nil,
      recovered: false
    })

    closing = %{
      reason: reason,
      tool: tool_name,
      count: count,
      result_text: result_text,
      step: step,
      corroborated: policy.corroborated,
      last: Map.new(last)
    }

    {:continue, Map.put(payload, :closing, closing)}
  end

  defp halt_after_closing(job_id, parsed, payload, budget, step, closing) do
    Logger.info(
      "[llm_react] #{job_id} step #{step}: closing turn answered with '#{parsed.tool}', not done — " <>
        "halting as #{closing.reason} on '#{closing.tool}'"
    )

    EventLog.append("job:#{job_id}", "closing_turn_ignored", %{
      tool: parsed.tool,
      params: parsed.params,
      step: step,
      halted_on: closing.tool,
      offered_at: closing.step
    })

    extra =
      %{
        stalls: closing.count,
        poll_corroborated: closing.corroborated,
        repeat_count: closing.count + 1,
        closing_turn: :ignored
      }
      |> Map.merge(last_fields(Map.to_list(closing.last)))

    halt_guard(
      job_id,
      closing.tool,
      payload,
      budget,
      step,
      closing.reason,
      closing.result_text,
      "repeated identical call returned identical results; the closing turn called a tool instead of done",
      extra
    )
  end

  defp closing_meta(meta, %{closing: %{reason: reason}}, "done"),
    do: Map.put(meta, :closed_after, reason)

  defp closing_meta(meta, _payload, _tool), do: meta

  defp last_fields(last) do
    case Keyword.get(last, :failure) do
      nil -> %{last_ok: Keyword.get(last, :ok) == true}
      f -> %{last_ok: Keyword.get(last, :ok) == true, halt_failure: f}
    end
  end

  defp last_outcome(%{ok: true}), do: [ok: true]

  defp last_outcome(observation),
    do: [ok: false, failure: Map.get(observation, :failure_class) || :failed]

  defp halt_churn(job_id, tool_name, payload, budget, step, streak, last) do
    result_text = RepeatGuard.churn_result_text(tool_name, streak, payload.last_result)

    Logger.info(
      "[llm_react] #{job_id} step #{step}: churn — #{streak + 1} identical '#{tool_name}' " <>
        "calls (results differed), auto-completing"
    )

    halt_guard(
      job_id,
      tool_name,
      payload,
      budget,
      step,
      :churn,
      result_text,
      "the same call repeated #{streak + 1} times with identical parameters",
      Map.merge(%{identical_calls: streak + 1, repeat_count: streak + 1}, last_fields(last))
    )
  end

  defp halt_path_unresolved(
         job_id,
         tool_name,
         payload,
         budget,
         step,
         {:halt, dir, attempts},
         observation
       ) do
    result_text = PathRetry.halt_text(dir, attempts, Map.get(observation, :error))

    Logger.info(
      "[llm_react] #{job_id} step #{step}: path_unresolved — #{length(attempts)} misses under #{dir}, auto-completing"
    )

    halt_guard(
      job_id,
      tool_name,
      payload,
      budget,
      step,
      :path_unresolved,
      result_text,
      "#{length(attempts)} paths under #{dir} did not resolve",
      %{directory: dir, attempts: attempts}
    )
  end

  defp halt_name_unresolved(
         job_id,
         tool_name,
         payload,
         budget,
         step,
         {:halt, noun, attempts},
         observation
       ) do
    result_text = NameRetry.halt_text(noun, attempts, Map.get(observation, :error))

    Logger.info(
      "[llm_react] #{job_id} step #{step}: name_unresolved — #{length(attempts)} #{noun} names missed, auto-completing"
    )

    halt_guard(
      job_id,
      tool_name,
      payload,
      budget,
      step,
      :name_unresolved,
      result_text,
      "#{length(attempts)} #{noun} names did not exist",
      %{noun: noun, attempts: attempts}
    )
  end

  @doc false
  def track_name_retry(job_id, tool_name, payload, observation, step) do
    prior = Map.get(payload, :name_misses, %{})
    {misses, verdict} = NameRetry.track(prior, tool_name, observation, step)

    case verdict do
      {:escape, noun, attempts} ->
        EventLog.append("job:#{job_id}", "name_escape", %{
          tool: tool_name,
          step: step,
          noun: noun,
          attempts: attempts,
          cap: NameRetry.cap()
        })

        Logger.info(
          "[llm_react] #{job_id} step #{step}: name escape — #{length(attempts)} #{noun} names missed"
        )

        {NameRetry.escape_observation(observation, noun, attempts), misses, verdict}

      _ ->
        {observation, misses, verdict}
    end
  rescue
    _ -> {observation, Map.get(payload, :name_misses, %{}), :none}
  end

  @doc false
  def track_path_retry(job_id, tool_name, params, payload, observation, step) do
    prior = Map.get(payload, :path_misses, %{})
    {misses, verdict} = PathRetry.track(prior, tool_name, params, observation, step)

    case verdict do
      {:escape, dir, attempts} ->
        EventLog.append("job:#{job_id}", "path_escape", %{
          tool: tool_name,
          step: step,
          directory: dir,
          attempts: attempts,
          cap: PathRetry.cap()
        })

        Logger.info(
          "[llm_react] #{job_id} step #{step}: path escape — #{length(attempts)} misses under #{dir}"
        )

        {PathRetry.escape_observation(observation, dir, attempts), misses, verdict}

      _ ->
        {observation, misses, verdict}
    end
  rescue
    _ -> {observation, Map.get(payload, :path_misses, %{}), :none}
  end

  defp lifted_meta(meta, parsed) do
    case Map.get(parsed, :lifted, []) do
      [_ | _] = keys -> Map.put(meta, :flat_params_lifted, keys)
      _ -> meta
    end
  end

  defp note_flat_params_lifted(job_id, parsed, step) do
    case Map.get(parsed, :lifted, []) do
      [_ | _] = keys ->
        EventLog.append("job:#{job_id}", "flat_params_lifted", %{
          step: step,
          tool: parsed.tool,
          keys: keys
        })

      _ ->
        :ok
    end
  end

  defp halt_guard(job_id, tool_name, payload, budget, step, reason, result_text, why, extra) do
    EventLog.append(
      "job:#{job_id}",
      "auto_done",
      Map.merge(
        %{reason: reason, tool: tool_name, step: step, last_result: payload.last_result},
        extra
      )
    )

    ContextBuffer.push(
      job_id,
      "tool_call",
      Jason.encode!(%{
        thought: "Auto-done: #{reason} — #{why}",
        tool: "done",
        params: %{result: result_text}
      }),
      %{step: step, tool_name: "done", failure_class: nil, recovered: false}
    )

    ContextBuffer.push(
      job_id,
      "observation",
      %{ok: true, value: %{result: result_text}},
      %{
        step: step,
        tool_name: "done",
        failure_class: nil,
        recovered: false,
        actual_outcome: "auto_done_repeat",
        auto_done_reason: reason,
        auto_done_tool: tool_name,
        last_ok: Map.get(extra, :last_ok) == true
      }
      |> Map.merge(Map.take(extra, [:halt_failure, :repeat_count]))
    )

    save_slot_on_completion(job_id)
    verified = verify_completion(job_id, step, budget, payload, halted: true)
    ContextBuffer.snapshot(job_id)

    {:done,
     %{job_id: job_id, steps: step, result: result_text, auto_done: reason, verified: verified}}
  end

  defp do_handle_action(job_id, parsed, payload, budget, step, current_call, policy) do
    ContextBuffer.push(
      job_id,
      "tool_call",
      Jason.encode!(%{thought: parsed.thought, tool: parsed.tool, params: parsed.params}),
      %{step: step, tool_name: parsed.tool, failure_class: nil, recovered: false}
      |> closing_meta(payload, parsed.tool)
      |> lifted_meta(parsed)
    )

    note_flat_params_lifted(job_id, parsed, step)
    note_params_undecodable(job_id, parsed, step)
    note_reply_parse_repaired(job_id, parsed, step)

    if parsed.tool == "done" and is_map(payload.closing) do
      EventLog.append("job:#{job_id}", "closing_turn_written", %{
        step: step,
        status: DoneStatus.normalize(parsed.params),
        halted_on: payload.closing.tool,
        offered_at: payload.closing.step
      })
    end

    maybe_inline_annotation(job_id, parsed, payload, step)
    maybe_phase_shadow(job_id, parsed, payload, step)
    Crane.PhaseLive.observe_step(job_id, parsed, payload)

    case parsed.tool do
      "done" ->
        parsed = stringify_done_result(parsed)
        cut_rework? = dialogue_result_cut?(parsed, payload, step)
        parsed = if cut_rework?, do: parsed, else: mark_cut_result(parsed)

        status = DoneStatus.normalize(parsed.params)
        result_text = parsed.params |> Map.get("result", "") |> to_string()

        decision =
          cond do
            review_verdict_missing?(parsed.params, payload, step) ->
              {:review_rework, status}

            petition_passed_unclaimed?(job_id, payload, status, step) ->
              {:petition_rework, status}

            cut_rework? or dialogue_result_missing?(parsed.params, payload, step) ->
              {:empty_result_rework, status}

            pre_work_decline?(job_id, parsed.params, payload, status, step) ->
              EventLog.append("job:#{job_id}", "pre_work_decline", %{
                step: step,
                missing: DoneStatus.stated(parsed.params, :missing),
                sub_goal: payload.orchestrator_sub_goal
              })

              {:accept, :unchecked}

            true ->
              review_report(job_id, status, result_text, payload, step)
              |> pending_correction(job_id, status, payload, step)
          end

        case decision do
          {:review_rework, status} ->
            rework_review(job_id, parsed, payload, step, status, current_call)

          {:petition_rework, status} ->
            rework_petition(job_id, parsed, payload, step, status, current_call)

          {:empty_result_rework, status} ->
            rework_empty_result(job_id, parsed, payload, step, status, current_call)

          {:rework, verdict} ->
            rework_report(job_id, parsed, payload, step, verdict, current_call)

          {:correct, pending} ->
            rework_correction(job_id, parsed, payload, step, pending, current_call)

          {:accept, verdict} ->
            case park_decision(job_id, status, result_text, verdict, payload) do
              {:park, question} ->
                initiate_park(
                  job_id,
                  parsed,
                  payload,
                  step,
                  status,
                  result_text,
                  verdict,
                  question
                )

              nil ->
                case await_decision(job_id, status, verdict, payload) do
                  {:await, handles, groups} ->
                    initiate_await(
                      job_id,
                      parsed,
                      payload,
                      step,
                      status,
                      result_text,
                      verdict,
                      handles,
                      groups
                    )

                  nil ->
                    accept_done(
                      job_id,
                      parsed.thought,
                      parsed.params,
                      payload,
                      budget,
                      step,
                      status,
                      result_text,
                      verdict
                    )
                end
            end
        end

      tool_name ->
        case unreadable_params_message(parsed) do
          message when is_binary(message) ->
            refuse_unreadable_params(
              job_id,
              tool_name,
              parsed,
              payload,
              step,
              message,
              current_call,
              policy
            )

          nil ->
            case gate_decision(job_id, tool_name, parsed.params, payload) do
              {:deny, reason, message} ->
                target = Crane.Jobs.RestrictionRefusal.call_target(parsed.params)

                deny_gated_tool(
                  job_id,
                  tool_name,
                  payload,
                  step,
                  reason,
                  message,
                  current_call,
                  policy,
                  target
                )

              _admitted ->
                case depth_decay_denial(job_id, payload, tool_name, parsed.params) do
                  {free, message} ->
                    deny_depth_decayed(
                      job_id,
                      tool_name,
                      payload,
                      step,
                      free,
                      message,
                      current_call,
                      policy
                    )

                  nil ->
                    case constraint_denial_reason(
                           with_tree_conversation(payload, job_id, tool_name),
                           tool_name
                         ) do
                      nil ->
                        case effect_repeat(job_id, payload, tool_name, parsed.params) do
                          nil ->
                            do_dispatch_action(
                              job_id,
                              tool_name,
                              parsed,
                              payload,
                              budget,
                              step,
                              current_call,
                              policy
                            )

                          {source, entry} ->
                            deny_repeated_effect(
                              job_id,
                              tool_name,
                              payload,
                              step,
                              entry,
                              source,
                              current_call,
                              policy
                            )
                        end

                      reason ->
                        deny_constrained_tool(
                          job_id,
                          tool_name,
                          payload,
                          step,
                          reason,
                          current_call,
                          policy
                        )
                    end
                end
            end
        end
    end
  end

  @doc false
  def with_tree_conversation(payload, job_id, tool_name) do
    if is_nil(Map.get(payload, :conversation_id)) and
         Crane.Jobs.Instructions.delivery_tool?(tool_name) do
      Map.put(payload, :tree_conversation_id, Crane.Context.Provenance.conversation_id(job_id))
    else
      payload
    end
  rescue
    _ -> payload
  catch
    :exit, _ -> payload
  end

  @doc false
  def denied_tool_names(payload) do
    case Map.get(payload, :constraints) do
      %{} = c ->
        if zero_ceiling?(Map.get(c, "max_tool_calls")) do
          :all
        else
          named = c |> Map.get("deny_tools", []) |> List.wrap() |> Enum.filter(&is_binary/1)

          closed =
            case Map.get(c, "max_calls_per_tool") do
              %{} = caps -> for {name, cap} <- caps, is_binary(name), zero_ceiling?(cap), do: name
              _ -> []
            end

          Enum.uniq(named ++ Enum.sort(closed))
        end

      _ ->
        []
    end
  end

  defp zero_ceiling?(n), do: is_integer(n) and n <= 0
  @doc false
  def called_tool_names(turns) when is_list(turns) do
    turns
    |> Enum.filter(&(is_map(&1) and Map.get(&1, :role) == "tool_call"))
    |> Enum.map(fn t ->
      meta = Map.get(t, :meta) || %{}
      Map.get(meta, :tool_name) || Map.get(meta, "tool_name")
    end)
    |> Enum.filter(&(is_binary(&1) and &1 != "" and &1 != "done"))
    |> Enum.uniq()
  end

  def called_tool_names(_), do: []

  @doc false
  def constraint_denial_reason(payload, tool_name) do
    constraints = Map.get(payload, :constraints) || %{}
    deny_tools = Map.get(constraints, "deny_tools", [])
    max_calls = Map.get(constraints, "max_tool_calls")
    tool_cap = constraints |> Map.get("max_calls_per_tool", %{}) |> Map.get(tool_name)

    cond do
      tool_name in deny_tools ->
        "tool '#{tool_name}' is denied by this sub-goal's restriction constraints"

      is_integer(max_calls) and payload.restricted_tool_calls >= max_calls ->
        "sub-goal tool-call budget exhausted (max_tool_calls=#{max_calls})"

      is_integer(tool_cap) and
          Map.get(Map.get(payload, :tool_call_counts, %{}), tool_name, 0) >= tool_cap ->
        "this job's '#{tool_name}' budget is spent (#{tool_cap} call(s)); finish with what you have"

      denial = Crane.Jobs.Instructions.denial_reason(payload, tool_name) ->
        denial

      true ->
        nil
    end
  end

  @doc false
  def count_capped_call(counts, _tool_name, %{ok: false, failure_class: :schema})
      when is_map(counts),
      do: counts

  def count_capped_call(counts, tool_name, %{ok: false} = observation) when is_map(counts) do
    if is_nil(PathRetry.miss_ancestor(observation)) and is_nil(NameRetry.miss(observation)),
      do: Map.update(counts, tool_name, 1, &(&1 + 1)),
      else: counts
  end

  def count_capped_call(counts, tool_name, _observation) when is_map(counts),
    do: Map.update(counts, tool_name, 1, &(&1 + 1))

  defp inherited_effect_repeat(payload, tool_name, params) do
    case payload.completed_effects do
      [] -> nil
      effects -> Crane.Jobs.EffectLedger.repeat_of(effects, tool_name, params || %{})
    end
  rescue
    _ -> nil
  end

  @doc false
  def effect_repeat(job_id, payload, tool_name, params) do
    hit =
      case inherited_effect_repeat(payload, tool_name, params) do
        nil ->
          case own_effect_repeat(job_id, tool_name, params) do
            nil -> lineage_effect_repeat(job_id, payload, tool_name, params)
            own -> own
          end

        entry ->
          {:inherited, entry}
      end

    case hit do
      nil -> nil
      hit -> deliberate_rerun(job_id, payload, tool_name, params || %{}, hit)
    end
  end

  defp deliberate_rerun(job_id, payload, tool_name, params, {source, entry} = hit) do
    with %{disarm: param} <- Crane.Jobs.EffectLedger.declared_effect(tool_name),
         reason when is_binary(reason) <- Map.get(params, param),
         reason = reason |> String.trim() |> String.slice(0, 500),
         true <- String.length(reason) >= 15,
         false <- Map.get(entry, :in_flight, false) == true do
      scope = disarm_scope(payload, job_id, entry)
      identity = Map.get(entry, :identity) || %{}

      case Crane.Jobs.LineageEffects.disarm(scope, tool_name, identity, job_id, reason) do
        :ok ->
          Logger.warning(
            "[llm_react] #{job_id}: '#{tool_name}' repeat guard DISARMED once (#{source}) — #{reason}"
          )

          EventLog.append("job:#{job_id}", "effect_guard_disarmed", %{
            tool: tool_name,
            scope: to_string(source),
            disarm_scope: scope,
            identity_sha256:
              identity
              |> :erlang.term_to_binary()
              |> then(&:crypto.hash(:sha256, &1))
              |> Base.encode16(case: :lower)
              |> String.slice(0, 16),
            reason: reason,
            by_job: Map.get(entry, :job_id),
            completed_at_step: Map.get(entry, :step),
            cap_reached: Map.get(entry, :cap_reached)
          })

          nil

        {:used, used} ->
          {source, Map.put(entry, :disarm_used, used)}
      end
    else
      _ -> hit
    end
  rescue
    _ -> hit
  end

  defp disarm_scope(payload, job_id, entry) do
    case {Map.get(entry, :source), Map.get(payload, :conversation_id)} do
      {src, conv} when src in [:conversation, "conversation"] and not is_nil(conv) ->
        "conv:#{payload.channel}:#{conv}"

      _ ->
        Crane.Jobs.LineageEffects.root_for(payload, job_id)
    end
  end

  defp lineage_effect_repeat(job_id, payload, tool_name, params) do
    with true <- Application.get_env(:crane, :lineage_effect_guard, true),
         decl when not is_nil(decl) <- Crane.Jobs.EffectLedger.declared_effect(tool_name),
         root when is_binary(root) <- Crane.Jobs.LineageEffects.root_for(payload, job_id) do
      case Crane.Jobs.LineageEffects.repeat_of(root, job_id, tool_name, params || %{}) do
        %{} = entry ->
          {:lineage, entry}

        nil ->
          case Crane.Jobs.LineageEffects.claim(root, job_id, tool_name, params || %{}) do
            :ok -> nil
            {:in_flight, entry} -> {:lineage, entry}
          end
      end
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp own_effect_repeat(job_id, tool_name, params) do
    with true <- Application.get_env(:crane, :own_effect_guard, true),
         decl when not is_nil(decl) <- Crane.Jobs.EffectLedger.declared_effect(tool_name),
         effects when effects != [] <-
           Crane.Jobs.EffectLedger.completed(ContextBuffer.get(job_id)),
         %{} = entry <- Crane.Jobs.EffectLedger.repeat_of(effects, tool_name, params || %{}) do
      {:own, entry}
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc false
  def expire_fork_depth_grace(job_id, payload, step) do
    grace = Application.get_env(:crane, :phase_fork_depth_grace_turns, 2)

    if payload.phase_fork_meta != nil and payload.delegation_depth > 0 and step > grace do
      if step == grace + 1 do
        ContextBuffer.merge_job_meta(job_id, %{delegation_depth: 0})

        EventLog.append("job:#{job_id}", "fork_depth_grace_expired", %{
          carried_depth: payload.delegation_depth,
          grace_turns: grace
        })
      end

      %{payload | delegation_depth: 0}
    else
      payload
    end
  rescue
    _ -> payload
  end

  defp depth_decay_denial(job_id, payload, tool_name, params) do
    case payload.delegation_depth do
      0 ->
        nil

      depth ->
        Crane.Delegation.Authority.depth_denial(tool_name, params || %{}, depth, payload.actor_id,
          channel: payload.channel,
          job_id: job_id,
          record: false
        )
    end
  rescue
    _ -> nil
  end

  defp deny_depth_decayed(job_id, tool_name, payload, step, free, message, current_call, policy) do
    Logger.warning(
      "[llm_react] #{job_id} step #{step}: refused '#{tool_name}' — authority decayed at " <>
        "delegation depth #{payload.delegation_depth} (free hops: #{free})"
    )

    EventLog.append("job:#{job_id}", "delegation_depth_denied", %{
      tool: tool_name,
      step: step,
      depth: payload.delegation_depth,
      free_hops: free
    })

    observation = %{ok: false, failure_class: :schema, error: message, recovery: :skipped}

    ContextBuffer.push(job_id, "observation", observation, %{
      step: step,
      tool_name: tool_name,
      failure_class: :schema,
      recovered: false,
      expected_outcome: nil,
      actual_outcome: "failure:schema"
    })

    continue_after_denial(job_id, tool_name, payload, step, current_call, observation, policy)
  end

  defp deny_repeated_effect(job_id, tool_name, payload, step, entry, source, current_call, policy) do
    {message, event, where} =
      case {source, Map.get(entry, :source)} do
        {:own, _} ->
          {Crane.Jobs.EffectLedger.own_denial_message(entry), "own_effect_denied",
           "earlier in this same job"}

        {:lineage, _} ->
          {Crane.Jobs.LineageEffects.denial_message(entry), "lineage_effect_denied",
           "another job in this lineage (#{Map.get(entry, :job_id) || "?"})"}

        {_, :conversation} ->
          {Crane.Jobs.EffectLedger.conversation_denial_message(entry),
           "conversation_effect_denied", "an earlier turn of this conversation"}

        _ ->
          {Crane.Jobs.EffectLedger.denial_message(entry), "inherited_effect_denied",
           "the context this job was forked from"}
      end

    message =
      if Map.get(entry, :in_flight) == true,
        do: message,
        else: message <> Crane.Jobs.EffectLedger.repeat_note(tool_name, entry)

    Logger.warning(
      "[llm_react] #{job_id} step #{step}: refused '#{tool_name}' — already completed by #{where}"
    )

    EventLog.append("job:#{job_id}", event, %{
      tool: tool_name,
      step: step,
      identity: entry.identity,
      completed_at_step: entry[:step],
      in_flight: Map.get(entry, :in_flight, false),
      by_job: Map.get(entry, :job_id),
      cap_reached: Map.get(entry, :cap_reached),
      disarm_used: if(Map.get(entry, :disarm_used), do: true, else: nil)
    })

    observation = %{ok: false, failure_class: :schema, error: message, recovery: :skipped}

    ContextBuffer.push(job_id, "observation", observation, %{
      step: step,
      tool_name: tool_name,
      failure_class: :schema,
      recovered: false,
      expected_outcome: nil,
      actual_outcome: "failure:schema"
    })

    continue_after_denial(
      job_id,
      tool_name,
      payload,
      step,
      current_call,
      observation,
      policy,
      if(source == :own and Map.get(entry, :in_flight) != true, do: :effect_done, else: :denied)
    )
  end

  defp deny_constrained_tool(
         job_id,
         tool_name,
         payload,
         step,
         {:instruction, unit, reason},
         current_call,
         policy
       ) do
    Logger.warning(
      "[llm_react] #{job_id} step #{step}: refused '#{tool_name}' — sender's instruction: #{Map.get(unit, "quote")}"
    )

    EventLog.append("job:#{job_id}", "instruction_denied", %{
      tool: tool_name,
      step: step,
      kind: Map.get(unit, "kind"),
      stance: Map.get(unit, "stance"),
      quote: Map.get(unit, "quote"),
      instructed_at: Map.get(unit, "at"),
      source: Map.get(unit, "source")
    })

    observation = %{ok: false, failure_class: :schema, error: reason, recovery: :skipped}

    ContextBuffer.push(job_id, "observation", observation, %{
      step: step,
      tool_name: tool_name,
      failure_class: :schema,
      recovered: false,
      expected_outcome: nil,
      actual_outcome: "failure:schema"
    })

    continue_after_denial(job_id, tool_name, payload, step, current_call, observation, policy)
  end

  defp deny_constrained_tool(job_id, tool_name, payload, step, reason, current_call, policy) do
    Logger.warning(
      "[llm_react] #{job_id} step #{step}: denied '#{tool_name}' by sub-goal constraints: #{reason}"
    )

    EventLog.append("job:#{job_id}", "sub_goal_constraint_denied", %{
      tool: tool_name,
      reason: reason,
      step: step
    })

    observation = %{ok: false, failure_class: :schema, error: reason, recovery: :skipped}

    ContextBuffer.push(job_id, "observation", observation, %{
      step: step,
      tool_name: tool_name,
      failure_class: :schema,
      recovered: false,
      expected_outcome: nil,
      actual_outcome: "failure:schema"
    })

    continue_after_denial(job_id, tool_name, payload, step, current_call, observation, policy)
  end

  @doc false
  def gate_decision(job_id, tool_name, params, payload) do
    Crane.Mandate.Gate.decide(
      tool_name,
      params || %{},
      %{job_id: job_id, channel: payload.channel, principal: payload.actor_id},
      record: false
    )
  end

  @doc false
  @spec denial_reason_text(term()) :: String.t()
  def denial_reason_text(reason) when is_binary(reason), do: reason

  def denial_reason_text(reason) when is_atom(reason) and not is_nil(reason),
    do: Atom.to_string(reason)

  def denial_reason_text({kind, detail})
      when is_atom(kind) and (is_atom(detail) or is_binary(detail)),
      do: "#{kind}: #{detail}"

  def denial_reason_text(reason), do: inspect(reason, limit: 10, printable_limit: 200)
  @doc false
  def unreadable_params_message(parsed) do
    if Application.get_env(:crane, :refuse_unreadable_params, true),
      do: LlmPrompt.Parser.unrunnable_reason(parsed),
      else: nil
  rescue
    _ -> nil
  end

  defp refuse_unreadable_params(
         job_id,
         tool_name,
         parsed,
         payload,
         step,
         message,
         current_call,
         policy
       ) do
    Logger.info(
      "[llm_react] #{job_id} step #{step}: '#{tool_name}' not run, its params could not be read"
    )

    EventLog.append("job:#{job_id}", "unreadable_params_refused", %{
      tool: tool_name,
      step: step,
      misnested: Map.get(parsed, :params_misnested, false) == true,
      undecodable: Map.get(parsed, :params_undecodable, false) == true
    })

    observation = %{
      ok: false,
      failure_class: :malformed_output,
      error: message,
      recovery: :skipped
    }

    ContextBuffer.push(job_id, "observation", observation, %{
      step: step,
      tool_name: tool_name,
      failure_class: :malformed_output,
      recovered: false,
      expected_outcome: nil,
      actual_outcome: "failure:malformed_output"
    })

    continue_after_denial(job_id, tool_name, payload, step, current_call, observation, policy)
  end

  defp deny_gated_tool(
         job_id,
         tool_name,
         payload,
         step,
         reason,
         message,
         current_call,
         policy,
         target
       ) do
    denial_text = denial_reason_text(reason)

    Logger.warning(
      "[llm_react] #{job_id} step #{step}: denied '#{tool_name}' (#{denial_text}) for channel #{inspect(payload.channel)}"
    )

    EventLog.append("job:#{job_id}", "channel_denied", %{
      tool: tool_name,
      channel: payload.channel,
      step: step,
      reason: denial_text,
      target: target
    })

    observation = %{ok: false, failure_class: :schema, error: message, recovery: :skipped}

    ContextBuffer.push(job_id, "observation", observation, %{
      step: step,
      tool_name: tool_name,
      failure_class: :schema,
      recovered: false,
      expected_outcome: nil,
      actual_outcome: "failure:schema"
    })

    continue_after_denial(job_id, tool_name, payload, step, current_call, observation, policy)
  end

  defp continue_after_denial(
         job_id,
         tool_name,
         payload,
         step,
         current_call,
         observation,
         policy,
         denial \\ :denied
       ) do
    {no_progress, obs_fp} = RepeatGuard.track(payload, current_call, observation)
    policy = policy || RepeatGuard.policy(nil, elem(current_call, 1), [], tool_name)
    maybe_warn_no_progress(job_id, tool_name, no_progress, policy, step)
    streak = same_tool_streak(payload, tool_name)
    maybe_warn_loop(job_id, tool_name, streak, step, nil, observation: observation)

    updated_payload =
      %{payload | last_tool_call: current_call}
      |> Map.put(:no_progress_count, no_progress)
      |> Map.put(:last_obs_fp, obs_fp)
      |> Map.put(:same_tool_streak, streak)

    if no_progress > 0 and RepeatGuard.halt?(no_progress, policy) do
      halt_no_progress(job_id, tool_name, updated_payload, payload.recovery_budget, step, policy,
        ok: false,
        failure: denial
      )
    else
      {:continue, updated_payload}
    end
  end

  defp do_dispatch_action(job_id, tool_name, parsed, payload, budget, step, current_call, policy) do
    dispatch = ExpertiseDirectoryServer.dispatch(tool_name)

    {routed_actor, _dispatch_mode} =
      case dispatch do
        {:direct, actor_id, _module} -> {actor_id, :actor}
        {:agent, actor_id} -> {actor_id, :agent_actor}
        {:not_found} -> {nil, :not_found}
      end

    {observation, new_budget, halt?} =
      case dispatch do
        {:direct, _actor_id, module} ->
          if serve_from_record?(tool_name, parsed.params, payload, current_call, policy) do
            served_from_record(job_id, tool_name, parsed.params, payload, budget, step)
          else
            act_with_recovery(job_id, tool_name, parsed.params, budget, module)
          end

        {:agent, actor_id} ->
          if payload.parent_job != nil do
            act_with_recovery(job_id, tool_name, parsed.params, budget)
          else
            delegate_to_agent(job_id, actor_id, parsed, budget, step)
          end

        {:not_found} ->
          act_with_recovery(job_id, tool_name, parsed.params, budget)
      end

    {observation, path_misses, path_verdict} =
      track_path_retry(job_id, tool_name, parsed.params, payload, observation, step)

    {observation, name_misses, name_verdict} =
      track_name_retry(job_id, tool_name, payload, observation, step)

    record_routing_outcome(job_id, tool_name, routed_actor, observation)
    maybe_detect_tool_gap(job_id, tool_name, routed_actor, observation, payload)
    record_tool_usage(job_id, tool_name, payload.actor_id)
    record_tool_failure(job_id, tool_name, payload.actor_id, observation)

    actual =
      cond do
        Map.get(observation, :ok) == true and Map.get(observation, :recovered) -> "partial"
        Map.get(observation, :ok) == true -> "success"
        true -> "failure:#{Map.get(observation, :failure_class, :unknown)}"
      end

    ContextBuffer.push(
      job_id,
      "observation",
      observation,
      NumberProvenance.tag(
        %{
          step: step,
          tool_name: tool_name,
          routed_to: routed_actor,
          failure_class: Map.get(observation, :failure_class),
          recovered: Map.get(observation, :recovered, false),
          expected_outcome: parsed.thought,
          actual_outcome: actual
        },
        tool_name
      )
    )

    maybe_record_lineage_effect(job_id, payload, tool_name, parsed, observation, step)
    maybe_record_obligation(job_id, payload, tool_name, parsed, observation, step)
    Crane.Jobs.FixMemory.observe(job_id, tool_name, parsed.params, observation, nil, step)
    tools_used = Crane.ToolBonding.after_call(payload, tool_name, observation, job_id)
    Crane.Discovery.Habit.after_call(payload, tool_name, parsed.params, observation)

    if halt? do
      save_slot_on_completion(job_id)
      ContextBuffer.snapshot(job_id)

      {:done,
       %{
         job_id: job_id,
         halted: true,
         reason: Map.get(observation, :halt_reason, :budget_exhausted),
         steps: step
       }}
    else
      last_result =
        if Map.get(observation, :ok), do: Map.get(observation, :value), else: payload.last_result

      {no_progress, obs_fp} = RepeatGuard.track(payload, current_call, observation)
      policy = policy || RepeatGuard.policy(nil, parsed.params, [], tool_name)
      path_signal? = PathRetry.signal?(path_verdict) or NameRetry.signal?(name_verdict)

      unless path_signal?,
        do: maybe_warn_no_progress(job_id, tool_name, no_progress, policy, step)

      new_streak = same_tool_streak(payload, tool_name)
      streak_params = same_tool_params(payload, current_call)

      unless path_signal?,
        do:
          maybe_warn_loop(job_id, tool_name, new_streak, step, streak_params,
            policy: policy,
            observation: observation
          )

      identical = RepeatGuard.track_identical(payload, current_call)
      unless path_signal?, do: maybe_warn_churn(job_id, tool_name, identical, policy, step)

      updated_payload =
        %{
          payload
          | recovery_budget: new_budget,
            last_tool_call: current_call,
            last_result: last_result
        }
        |> Map.put(:tools_used, tools_used)
        |> Map.put(:no_progress_count, no_progress)
        |> Map.put(:last_obs_fp, obs_fp)
        |> Map.put(:same_tool_streak, new_streak)
        |> Map.put(:same_tool_params, streak_params)
        |> Map.put(:identical_call_streak, identical)
        |> Map.put(:path_misses, path_misses)
        |> Map.put(:name_misses, name_misses)
        |> Map.put(:restricted_tool_calls, Map.get(payload, :restricted_tool_calls, 0) + 1)
        |> Map.put(
          :tool_call_counts,
          count_capped_call(Map.get(payload, :tool_call_counts, %{}), tool_name, observation)
        )

      cond do
        match?({:halt, _, _}, path_verdict) ->
          halt_path_unresolved(
            job_id,
            tool_name,
            updated_payload,
            new_budget,
            step,
            path_verdict,
            observation
          )

        match?({:halt, _, _}, name_verdict) ->
          halt_name_unresolved(
            job_id,
            tool_name,
            updated_payload,
            new_budget,
            step,
            name_verdict,
            observation
          )

        no_progress > 0 and RepeatGuard.halt?(no_progress, policy) ->
          halt_no_progress(
            job_id,
            tool_name,
            updated_payload,
            new_budget,
            step,
            policy,
            last_outcome(observation)
          )

        identical > 0 and RepeatGuard.churn_halt?(identical, policy) ->
          halt_churn(
            job_id,
            tool_name,
            updated_payload,
            new_budget,
            step,
            identical,
            last_outcome(observation)
          )

        Map.get(observation, :ok) and check_completion(updated_payload, tool_name, observation) ->
          Logger.info(
            "[llm_react] #{job_id} step #{step}: completion condition met after #{tool_name}"
          )

          EventLog.append("job:#{job_id}", "auto_done", %{
            reason: :completion_condition,
            tool: tool_name,
            step: step,
            result: last_result
          })

          save_slot_on_completion(job_id)
          verified = verify_completion(job_id, step, budget, updated_payload)
          ContextBuffer.snapshot(job_id)

          {:done,
           %{
             job_id: job_id,
             steps: step,
             result: last_result,
             auto_done: :completion_condition,
             verified: verified
           }}

        true ->
          {:continue, updated_payload}
      end
    end
  end

  @doc false
  def correct_poll_handle(job_id, %{tool: tool, params: %{} = params} = parsed, payload, step)
      when is_binary(tool) do
    with true <- Application.get_env(:crane, :poll_handle_correction, true),
         key when is_binary(key) <- poll_handle_param(tool),
         asked when is_binary(asked) <- Map.get(params, key),
         root = Crane.Jobs.Obligations.root_for(payload, job_id),
         {:ok, handle, distance} <- Crane.Jobs.Obligations.near_handle(root, asked) do
      EventLog.append("job:#{job_id}", "handle_corrected", %{
        tool: tool,
        step: step,
        param: key,
        asked: asked,
        used: handle,
        distance: distance
      })

      Logger.info(
        "[llm_react] #{job_id} step #{step}: '#{tool}' #{key} #{inspect(asked)} is no known handle; using #{inspect(handle)} (#{distance} characters apart)"
      )

      %{parsed | params: Map.put(params, key, handle)}
    else
      _ -> parsed
    end
  rescue
    _ -> parsed
  catch
    :exit, _ -> parsed
  end

  def correct_poll_handle(_job_id, parsed, _payload, _step), do: parsed

  defp poll_handle_param(tool) do
    with module when not is_nil(module) <- ExpertiseDirectoryServer.resolve_tool_module(tool),
         %Crane.Tool.Manifest{repeat: %{kind: :poll, handle: key}} <-
           Crane.Tool.Manifest.of(module) do
      key
    else
      _ -> nil
    end
  end

  @doc false
  def serve_from_record?(tool_name, payload, current_call, policy),
    do: serve_from_record?(tool_name, %{}, payload, current_call, policy)

  @doc false
  def serve_from_record?(tool_name, params, payload, current_call, policy) do
    Application.get_env(:crane, :repeat_serve_from_record, true) and
      RepeatGuard.serve_from_record?(
        payload,
        current_call,
        policy,
        read_only_tool?(tool_name, params)
      )
  end

  defp served_from_record(job_id, tool_name, params, payload, budget, step) do
    EventLog.append("job:#{job_id}", "served_from_record", %{
      tool: tool_name,
      params: params,
      step: step,
      identical_answers: Map.get(payload, :no_progress_count, 0) + 1
    })

    Logger.info(
      "[llm_react] #{job_id} step #{step}: '#{tool_name}' answered from the record (same call, same answer twice already)"
    )

    {RepeatGuard.served_observation(payload, budget), budget, false}
  end

  @doc false
  def reflexion_holdout?(job_id) when is_binary(job_id) do
    case Application.get_env(:crane, :reflexion_holdout_percent, 0) do
      pct when is_integer(pct) and pct > 0 -> :erlang.phash2(job_id, 100) < min(pct, 100)
      _ -> false
    end
  end

  def reflexion_holdout?(_), do: false

  @doc false
  def same_tool_streak(%{last_tool_call: {last_tool, _}} = payload, tool_name)
      when last_tool == tool_name do
    Map.get(payload, :same_tool_streak, 0) + 1
  end

  def same_tool_streak(_payload, _tool_name), do: 1

  @doc false
  def loop_warning_due?(streak),
    do: streak >= @same_tool_warn_every and rem(streak, @same_tool_warn_every) == 0

  defp maybe_warn_no_progress(job_id, tool_name, no_progress, policy, step) do
    if no_progress > 0 and RepeatGuard.final_warning?(no_progress, policy) do
      Logger.info(
        "[llm_react] #{job_id} step #{step}: progress warning (#{tool_name}, #{no_progress} stalls)"
      )

      EventLog.append("job:#{job_id}", "progress_warning", %{
        tool: tool_name,
        stalls: no_progress,
        step: step,
        kind: policy.kind,
        poll_corroborated: policy.corroborated
      })

      ContextBuffer.push(
        job_id,
        "plan",
        RepeatGuard.warning_text(policy, tool_name, no_progress),
        %{step: step, tool_name: "loop_guard", failure_class: nil, recovered: false}
      )
    end

    :ok
  end

  defp maybe_warn_churn(job_id, tool_name, identical, policy, step) do
    if identical > 0 and RepeatGuard.churn_warning?(identical, policy) do
      Logger.info(
        "[llm_react] #{job_id} step #{step}: churn warning (#{tool_name}, #{identical + 1} identical calls)"
      )

      EventLog.append("job:#{job_id}", "progress_warning", %{
        tool: tool_name,
        identical_calls: identical + 1,
        step: step,
        kind: :churn
      })

      ContextBuffer.push(job_id, "plan", RepeatGuard.churn_warning_text(tool_name, identical), %{
        step: step,
        tool_name: "loop_guard",
        failure_class: nil,
        recovered: false
      })
    end

    :ok
  end

  @doc false
  def same_tool_params(%{last_tool_call: {last_tool, _}} = payload, {tool_name, params})
      when last_tool == tool_name do
    [:erlang.phash2(params) | Map.get(payload, :same_tool_params, [])] |> Enum.take(12)
  end

  def same_tool_params(_payload, {_tool_name, params}), do: [:erlang.phash2(params)]

  @doc false
  def loop_warning_text(tool_name, streak, streak_params, opts \\ []) do
    policy = Keyword.get(opts, :policy)
    observation = Keyword.get(opts, :observation)

    all_distinct? =
      is_list(streak_params) and length(streak_params) >= min(streak, 12) and
        length(Enum.uniq(streak_params)) == length(streak_params)

    cond do
      corroborated_poll?(policy) and observation_ok?(observation) ->
        ceiling = Map.get(policy, :ceiling)

        "POLL NOTE: you have checked '#{tool_name}' on #{inspect(policy.handle)} #{streak} times in a row " <>
          "and each check returned the same still-running result. That is a status check of a real " <>
          "operation, not a loop" <>
          if(is_integer(ceiling), do: "; up to #{ceiling} identical checks are allowed", else: "") <>
          ". Each check costs a step. If you stop before it finishes, call done with status " <>
          "\"partial\" and say exactly this: the operation #{inspect(policy.handle)} is still running and " <>
          "its result will be picked up later. That wait is the ONLY reason to give — do not name any " <>
          "other cause (a missing file, a failed submission, a denied tool) that no observation of yours showed. " <>
          "This job then PAUSES rather than ending: once the operation finishes you are resumed here, " <>
          "with your context intact, to continue the rest of the task."

      all_distinct? ->
        "STREAK NOTE: you have called '#{tool_name}' #{streak} times in a row, each time with different " <>
          "parameters. That is not a loop if each call read something you still needed — if so, carry on, " <>
          "and do not re-issue a call you have already made. Keep the step budget in mind: once you have " <>
          "what the goal needs, write the conclusion. If the calls are NOT adding anything, call done with " <>
          "what you actually have: status \"partial\" or \"blocked\" and a result that says what is not done and why." <>
          last_observation_anchor(tool_name, observation)

      true ->
        "LOOP WARNING: you have now called '#{tool_name}' #{streak} times in a row. " <>
          "You appear to be looping. Unless each of these calls is making distinct, " <>
          "necessary progress toward the goal, stop and call done with what you actually " <>
          "have: status \"partial\" or \"blocked\" and a result that says what is not done " <>
          "and why. Do not report \"complete\" for work you did not finish, and do not " <>
          "promise to keep working after done — nothing runs after it." <>
          last_observation_anchor(tool_name, observation)
    end
  end

  defp corroborated_poll?(%{kind: :poll, corroborated: true, handle: handle})
       when not is_nil(handle),
       do: true

  defp corroborated_poll?(_), do: false

  defp observation_ok?(%{ok: true}), do: true
  defp observation_ok?(_), do: false
  @loop_anchor_clip 160
  defp last_observation_anchor(_tool_name, nil), do: ""

  defp last_observation_anchor(tool_name, %{ok: true} = obs) do
    " The \"why\" must be what your own observations showed. Your last observation: '#{tool_name}' " <>
      "succeeded (#{loop_anchor_clip(Map.get(obs, :value))}). Do not name a cause no observation showed."
  end

  defp last_observation_anchor(tool_name, %{ok: false} = obs) do
    " The \"why\" must be what your own observations showed. Your last observation: '#{tool_name}' " <>
      "failed (#{loop_anchor_clip(Map.get(obs, :error))}). Do not name a cause no observation showed."
  end

  defp last_observation_anchor(_tool_name, _), do: ""

  defp loop_anchor_clip(nil), do: "no detail"

  defp loop_anchor_clip(term) do
    text =
      if(is_binary(term),
        do: term,
        else: inspect(term, limit: 20, printable_limit: @loop_anchor_clip)
      )

    text = String.replace(text, ~r/\s+/, " ")

    if String.length(text) > @loop_anchor_clip,
      do: String.slice(text, 0, @loop_anchor_clip) <> "…",
      else: text
  end

  defp maybe_warn_loop(job_id, tool_name, streak, step, streak_params \\ nil, opts \\ []) do
    if loop_warning_due?(streak) do
      text = loop_warning_text(tool_name, streak, streak_params, opts)
      kind = loop_warning_kind(text)

      Logger.info(
        "[llm_react] #{job_id} step #{step}: soft loop warning (#{tool_name} x#{streak}, #{kind})"
      )

      EventLog.append("job:#{job_id}", "loop_warning", %{
        tool: tool_name,
        streak: streak,
        step: step,
        distinct_params: streak_params && length(Enum.uniq(streak_params)),
        kind: kind
      })

      ContextBuffer.push(job_id, "plan", text, %{
        step: step,
        tool_name: "loop_guard",
        failure_class: nil,
        recovered: false
      })
    end

    :ok
  end

  @doc false
  def loop_warning_kind("POLL NOTE" <> _), do: "poll_note"
  def loop_warning_kind("STREAK NOTE" <> _), do: "streak_note"
  def loop_warning_kind(_), do: "loop_warning"

  defp handle_llm_failure(job_id, failure_class, reason, payload, budget, step) do
    ContextBuffer.push(
      job_id,
      "tool_call",
      Jason.encode!(%{thought: "LLM call failed", tool: "__llm__", params: %{}}),
      %{step: step, tool_name: "__llm__", failure_class: failure_class, recovered: false}
    )

    recovery =
      if failure_class in [:timeout, :malformed_output] and budget.retries > 0,
        do: :retry,
        else: :skipped

    ContextBuffer.push(
      job_id,
      "observation",
      %{
        ok: false,
        failure_class: failure_class,
        error: reason,
        recovery: recovery,
        budget_remaining: budget
      },
      %{step: step, tool_name: "__llm__", failure_class: failure_class, recovered: false}
    )

    case failure_class do
      :execution ->
        save_slot_on_completion(job_id)
        ContextBuffer.snapshot(job_id)
        {:done, %{job_id: job_id, halted: true, reason: :llm_unavailable, steps: step}}

      fc when fc in [:timeout, :malformed_output] ->
        if budget.retries > 0 do
          new_budget = %{budget | retries: budget.retries - 1}

          Logger.warning(
            "[llm_react] #{job_id} step #{step}: #{fc}, retrying (#{new_budget.retries} left)"
          )

          {:retry, %{payload | recovery_budget: new_budget}}
        else
          ContextBuffer.snapshot(job_id)
          {:done, %{job_id: job_id, halted: true, reason: :budget_exhausted, steps: step}}
        end

      other ->
        Logger.error(
          "[llm_react] #{job_id} step #{step}: unhandled LLM failure class #{inspect(other)}"
        )

        ContextBuffer.snapshot(job_id)

        {:done,
         %{job_id: job_id, halted: true, reason: {:unhandled_llm_failure, other}, steps: step}}
    end
  end

  @doc false
  def act_with_recovery(job_id, tool_name, tool_params, budget, module \\ nil) do
    case do_tool_call(job_id, tool_name, tool_params, module) do
      {:ok, value} ->
        {%{ok: true, value: value, budget_remaining: budget}, budget, false}

      {:error, :loop, reason} ->
        obs = %{
          ok: false,
          failure_class: :loop,
          error: reason,
          recovery: :halted,
          halt_reason: :loop_failure,
          budget_remaining: budget
        }

        {obs, budget, true}

      {:error, fc, reason} when fc in [:execution, :timeout] ->
        attempt_retry(job_id, tool_name, tool_params, fc, reason, budget, module)

      {:error, fc, reason} ->
        {%{
           ok: false,
           failure_class: fc,
           error: reason,
           recovery: :skipped,
           budget_remaining: budget
         }, budget, false}
    end
  end

  defp do_tool_call(job_id, tool_name, tool_params, nil),
    do: ToolRunner.call(job_id, tool_name, tool_params)

  defp do_tool_call(job_id, tool_name, tool_params, module),
    do: ToolRunner.run(job_id, tool_name, module, tool_params)

  defp attempt_retry(job_id, tool_name, tool_params, fc, reason, budget, module) do
    if budget.retries > 0 do
      new_budget = %{budget | retries: budget.retries - 1}

      case do_tool_call(job_id, tool_name, tool_params, module) do
        {:ok, value} ->
          {%{
             ok: true,
             value: value,
             recovered: true,
             recovery: :retry,
             budget_remaining: new_budget
           }, new_budget, false}

        {:error, fc2, reason2} ->
          {%{
             ok: false,
             failure_class: fc2,
             error: reason2,
             recovery: :retry_failed,
             budget_remaining: new_budget
           }, new_budget, false}
      end
    else
      {%{
         ok: false,
         failure_class: fc,
         error: reason,
         recovery: :budget_exhausted,
         halt_reason: :budget_exhausted,
         budget_remaining: budget
       }, budget, true}
    end
  end

  defp delegate_to_agent(job_id, actor_id, parsed, budget, step) do
    goal =
      Map.get(parsed.params, "goal") ||
        Map.get(parsed.params, "prompt") ||
        "#{parsed.thought}\nRequested capability: #{parsed.tool}. Params: #{Jason.encode!(parsed.params)}"

    agent_dispatch_event_id = Ecto.UUID.generate()

    EventLog.append(
      "job:#{job_id}",
      "agent_dispatch",
      %{
        capability: parsed.tool,
        actor_id: actor_id,
        step: step,
        goal: String.slice(goal, 0, 200)
      },
      event_id: agent_dispatch_event_id
    )

    Logger.info(
      "[llm_react] #{job_id} step #{step}: '#{parsed.tool}' → specialist #{actor_id} (auto-delegation)"
    )

    case Crane.Tools.Delegate.execute(%{
           "__job_id__" => job_id,
           "goal" => goal,
           "actor_id" => actor_id,
           "causation_id" => agent_dispatch_event_id
         }) do
      {:ok, value} ->
        {%{ok: true, value: value, delegated_to: actor_id, budget_remaining: budget}, budget,
         false}

      {:error, fc, reason} ->
        {%{
           ok: false,
           failure_class: fc,
           error: reason,
           delegated_to: actor_id,
           recovery: :skipped,
           budget_remaining: budget
         }, budget, false}
    end
  end

  defp verify_completion(job_id, steps_run, budget, payload, opts \\ [])

  defp verify_completion(job_id, steps_run, budget, payload, opts) when is_list(opts),
    do:
      verify_completion(
        job_id,
        steps_run,
        budget,
        payload,
        DoneStatus.unstated(),
        :unchecked,
        opts
      )

  defp verify_completion(job_id, steps_run, budget, payload, status, report, opts \\ []) do
    actor_id = Map.get(payload, :actor_id)
    halted? = Keyword.get(opts, :halted, false)
    claimed? = not halted? and DoneStatus.claims_completion?(status)
    turns = ContextBuffer.get(job_id)
    observations = Enum.filter(turns, &(&1.role == "observation"))

    fail_count =
      Enum.count(observations, fn t ->
        case t.content do
          %{ok: false} -> true
          _ -> false
        end
      end)

    means = VerificationGate.means(Map.get(payload, :channel), Map.get(payload, :constraints))

    {evidence_status, evidence_cause, evidence_detail} =
      case VerificationGate.assess(turns, means) do
        {:verified, evidence} ->
          {:fresh, nil, evidence}

        {:unverified, :behavioral, reason} ->
          {:none, :behavioral, reason}

        {:unverified, :structural, reason} ->
          {:none, :structural, reason}
      end

    {report, report_support} =
      report_after_gate_with_support(
        report,
        claimed?,
        evidence_status,
        turns,
        Map.get(payload, :goal)
      )

    {evidence_status, evidence_cause, evidence_detail} =
      with :none <- evidence_status,
           true <- claimed? and Application.get_env(:crane, :readout_evidence, true),
           true <- Enum.all?(report_support, &Evidence.readout_ref?/1),
           {:verified, evidence} <-
             VerificationGate.readout_evidence(turns, report, report_support) do
        {:fresh, nil, evidence}
      else
        _ -> {evidence_status, evidence_cause, evidence_detail}
      end

    kind = verdict_label(report)

    if claimed? and evidence_status == :none and evidence_cause == :behavioral and
         kind != "contradicted",
       do: maybe_flag_unverified_completion(job_id, steps_run, actor_id, evidence_detail, kind)

    verified = %{
      ok: length(observations) > 0,
      steps_run: steps_run,
      observations: length(observations),
      failures_observed: fail_count,
      budget_remaining: budget,
      evidence: evidence_status,
      evidence_cause: evidence_cause,
      evidence_detail: evidence_detail,
      done_status: status,
      claimed: claimed?,
      halted: halted?,
      report_verdict: verdict_label(report),
      report_evidence: ReportCheck.evidence_lines(report),
      report_support: report_support,
      report_note:
        ReportCheck.disclosure(report,
          read_of: record_note_subject(report, turns),
          reads: report_reads(report, turns),
          calls: report_calls(report, turns)
        ),
      report_kind: ReportCheck.verdict_kind(report)
    }

    ContextBuffer.merge_job_meta(job_id, %{
      verification: verified,
      effects: ReportCheck.effects(turns),
      failure: ReportCheck.last_failure(turns),
      effect_ledger: safe_ledger(turns),
      obligations: safe_obligations(job_id, payload, :snapshot)
    })

    verified
  end

  @doc false
  def report_after_gate(report, claimed?, evidence_status, turns),
    do: report |> report_after_gate_with_support(claimed?, evidence_status, turns) |> elem(0)

  @doc false
  def report_after_gate_with_support(report, claimed?, evidence_status, turns, goal \\ nil) do
    conversation =
      if Application.get_env(:crane, :report_conversation_ranks, true),
        do: Crane.Jobs.ConversationEvidence.units(goal),
        else: []

    also = fn clause ->
      Crane.Jobs.ConversationEvidence.rank_claims(clause, conversation) != []
    end

    with :unchecked <- report,
         true <- claimed? and evidence_status == :none,
         true <- Application.get_env(:crane, :report_claim_typing, true),
         result_text when is_binary(result_text) <- done_result_text(turns),
         [_ | _] = claims <- ReportCheck.system_claim_clauses(result_text, also: also) do
      {unsupported, supported} =
        if Application.get_env(:crane, :report_readout_support, true),
          do:
            Evidence.partition(
              claims,
              Evidence.units(turns),
              [
                conversation: conversation,
                actions: Application.get_env(:crane, :report_action_support, true)
              ] ++
                record_support_opts(result_text, turns)
            ),
          else: {claims, []}

      support =
        Enum.map(supported, fn {clause, ref} -> ReportCheck.clip(clause) <> " ← " <> ref end)

      case unsupported do
        [] -> {report, support}
        rest -> {{:unverified, Enum.map(rest, &ReportCheck.clip/1)}, support}
      end
    else
      _ -> {report, []}
    end
  end

  defp record_support_opts(result_text, turns) do
    with true <- Application.get_env(:crane, :report_record_support, true),
         [_ | _] = records <- Crane.Jobs.RecordEvidence.units(turns) do
      [records: records, referent: Crane.Jobs.RecordEvidence.referent_fn(result_text, turns)]
    else
      _ -> []
    end
  end

  defp record_note_subject({:unverified, clauses}, turns) do
    with true <- Application.get_env(:crane, :report_record_note, true),
         text when is_binary(text) <- done_result_text(turns) do
      Crane.Jobs.RecordEvidence.note_subject(clauses, text, turns)
    else
      _ -> []
    end
  end

  defp record_note_subject(_, _), do: []
  defp report_reads({:unverified, [_ | _]}, turns), do: ReportCheck.read_tools(turns)
  defp report_reads(_, _), do: []
  defp report_calls({:unverified, [_ | _]}, turns), do: ReportCheck.call_tools(turns)
  defp report_calls(_, _), do: []

  defp done_result_text(turns) do
    turns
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
  end

  defp safe_ledger(turns) do
    Crane.Jobs.EffectLedger.completed(turns)
  rescue
    e ->
      Crane.FailSoft.record("llm_react.safe_ledger", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("llm_react.safe_ledger", {:exit, reason})
      []
  end

  defp maybe_record_lineage_effect(job_id, payload, tool_name, parsed, observation, step) do
    if Crane.Jobs.EffectLedger.declared_effect(tool_name) != nil do
      root = Crane.Jobs.LineageEffects.root_for(payload, job_id)

      turns = [
        %{
          role: "tool_call",
          content:
            Jason.encode!(%{tool: tool_name, params: parsed.params, thought: parsed.thought}),
          meta: %{step: step, tool_name: tool_name}
        },
        %{role: "observation", content: observation, meta: %{step: step, tool_name: tool_name}}
      ]

      landed =
        if Map.get(observation, :ok) == true,
          do: Crane.Jobs.LineageEffects.record(root, job_id, turns),
          else: []

      case landed do
        [] ->
          Crane.Jobs.LineageEffects.release(root, job_id, tool_name, parsed.params || %{})

        entries ->
          EventLog.append("job:#{job_id}", "lineage_effect_recorded", %{
            root: root,
            step: step,
            tools: Enum.map(entries, & &1.tool)
          })
      end
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp record_obligation_opened(job_id, payload, root, tool_name, step, e) do
    EventLog.append("job:#{job_id}", "obligation_opened", %{
      root: root,
      step: step,
      tool: tool_name,
      handle: e.handle
    })

    case Crane.Jobs.Instructions.assign_to_opened(payload, root, e) do
      %{} = unit ->
        EventLog.append("job:#{job_id}", "instruction_assigned", %{
          root: root,
          step: step,
          handle: e.handle,
          stance: Map.get(unit, "stance"),
          quote: Map.get(unit, "quote"),
          instructed_at: Map.get(unit, "at")
        })

      _ ->
        :ok
    end
  end

  defp maybe_record_obligation(job_id, payload, tool_name, parsed, observation, step) do
    root = Crane.Jobs.Obligations.root_for(payload, job_id)

    case Crane.Jobs.Obligations.observe(root, job_id, tool_name, parsed.params, observation, step) do
      {:opened_many, es} ->
        Enum.each(es, fn e ->
          record_obligation_opened(job_id, payload, root, tool_name, step, e)
        end)

      {:opened, e} ->
        record_obligation_opened(job_id, payload, root, tool_name, step, e)

      {:settled, e} ->
        EventLog.append("job:#{job_id}", "obligation_settled", %{
          root: root,
          step: step,
          tool: tool_name,
          handle: e.handle,
          outcome: e.outcome,
          opened_by: e.opened_by,
          artefacts: length(e.artefacts)
        })

      {:settled_many, es} ->
        Enum.each(es, fn e ->
          EventLog.append("job:#{job_id}", "obligation_settled", %{
            root: root,
            step: step,
            tool: tool_name,
            handle: e.handle,
            outcome: e.outcome,
            opened_by: e.opened_by,
            artefacts: length(e.artefacts)
          })
        end)

      {:delivered, es} ->
        EventLog.append("job:#{job_id}", "obligation_delivered", %{
          root: root,
          step: step,
          tool: tool_name,
          handles: Enum.map(es, & &1.handle)
        })

      :none ->
        :ok
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp safe_obligations(job_id, payload, which) do
    root = Crane.Jobs.Obligations.root_for(payload, job_id)

    case which do
      :open ->
        Crane.Jobs.Obligations.open_for(root, job_id)

      :outstanding ->
        Crane.Jobs.Obligations.outstanding_for(root, job_id)

      :snapshot ->
        Crane.Jobs.Obligations.snapshot(root)

      :started ->
        max(
          Crane.Jobs.Obligations.started_count_for(root, job_id),
          Crane.Jobs.Obligations.artefact_count_for(root, job_id)
        )
    end
  rescue
    _ -> if which == :started, do: 0, else: []
  catch
    :exit, _ -> if which == :started, do: 0, else: []
  end

  @doc false
  def maybe_record_hint(job_id, turns, goal, payload, step) do
    if Application.get_env(:crane, :record_hint, true) do
      lineage =
        try do
          Crane.Jobs.LineageEffects.entries(Crane.Jobs.LineageEffects.root_for(payload, job_id),
            except: job_id
          )
        rescue
          e ->
            Crane.FailSoft.record("llm_react.maybe_record_hint", e)
            []
        end

      %{line: line, available: available, answered: answered} =
        Crane.Jobs.RecordHint.build(turns,
          goal: goal,
          admitted?: &admitted_for_report?(job_id, &1, payload),
          read?: Application.get_env(:crane, :record_hint_answered, true) && (&read_only_tool?/2),
          lineage: lineage,
          obligations: safe_obligations(job_id, payload, :outstanding),
          requested: requested_count(payload, original_message(goal), job_id),
          requested_items: requested_items(payload, original_message(goal), job_id),
          started: safe_obligations(job_id, payload, :started)
        )

      if available != [] or (answered != [] and answered_changed?(job_id, answered)) do
        EventLog.append("job:#{job_id}", "record_hint", %{
          step: step,
          denied_but_available: available,
          answered: answered
        })
      end

      line
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp answered_changed?(job_id, answered) do
    meta = ContextBuffer.get_job_meta(job_id) || %{}

    if Map.get(meta, :record_hint_answered) == answered do
      false
    else
      ContextBuffer.merge_job_meta(job_id, %{record_hint_answered: answered})
      true
    end
  rescue
    _ -> true
  catch
    :exit, _ -> true
  end

  @doc false
  def maybe_source_hint(job_id, goal, payload, step) do
    with true <- Application.get_env(:crane, :source_hint, true),
         true <- Map.get(payload, :dialogue, false) == true do
      meta = ContextBuffer.get_job_meta(job_id) || %{}

      case Map.fetch(meta, :source_hint) do
        {:ok, cached} ->
          cached

        :error ->
          k = Application.get_env(:crane, :source_hint_k, 2)
          message = original_message(goal)
          exclude = source_hint_exclusions()
          spans = Crane.SourceIndex.spans(message, k: k, exclude: exclude)

          block =
            if spans == [],
              do: nil,
              else: Crane.SourceIndex.section(message, k: k, exclude: exclude)

          ContextBuffer.merge_job_meta(job_id, %{source_hint: block})

          if spans != [] do
            EventLog.append("job:#{job_id}", "source_hint", %{
              step: step,
              identifiers: spans |> Enum.flat_map(&(&1.hits ++ &1.partial)) |> Enum.uniq(),
              spans: Enum.map(spans, &"#{&1.path} L#{&1.l1}-#{&1.l2}"),
              chars: String.length(block || "")
            })
          end

          block
      end
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @doc false
  def source_hint_exclusions do
    ExpertiseDirectoryServer.list_tools() |> Enum.filter(&is_binary/1)
  rescue
    e ->
      Crane.FailSoft.record("llm_react.source_hint_exclusions", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("llm_react.source_hint_exclusions", {:exit, reason})
      []
  end

  defp requested_count(payload, message, job_id) do
    case Crane.Jobs.Obligations.requested_count_seam(payload) do
      :dialogue_reading -> Crane.Jobs.RequestReading.requested_count(message, job_id: job_id)
      :none -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp requested_items(payload, message, job_id) do
    if Map.get(payload, :dialogue) == true,
      do: Crane.Jobs.RequestReading.requested(message, job_id: job_id).items,
      else: []
  rescue
    e ->
      Crane.FailSoft.record("llm_react.requested_items", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("llm_react.requested_items", {:exit, reason})
      []
  end

  defp original_message(goal) when is_binary(goal) do
    case String.split(goal, "[Original message]\n", parts: 2) do
      [_, msg] -> msg
      _ -> goal
    end
  end

  defp original_message(_), do: ""

  @doc false
  def review_report(job_id, status, result_text, payload, step) do
    if Application.get_env(:crane, :report_check, true) do
      turns = ContextBuffer.get(job_id)

      verdict =
        ReportCheck.check(result_text, turns,
          admitted?: &admitted_for_report?(job_id, &1, payload),
          inherited: Map.get(payload, :completed_effects) || [],
          job_id: job_id,
          status: status,
          open: safe_obligations(job_id, payload, :open),
          requested: requested_count(payload, original_message(Map.get(payload, :goal)), job_id),
          goal: original_message(Map.get(payload, :goal)),
          goal_text: Map.get(payload, :goal),
          started: safe_obligations(job_id, payload, :started),
          prior_replies: prior_replies(payload),
          request_turns: Map.get(payload, :request_turns)
        )

      Crane.Jobs.ClaimReading.observe(job_id, result_text, verdict)

      rework_decision(payload, step, verdict)
    else
      {:accept, :unchecked}
    end
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} report check crashed (non-fatal): #{Exception.message(e)}"
      )

      {:accept, :unchecked}
  catch
    kind, reason ->
      Logger.warning(
        "[llm_react] #{job_id} report check failed (non-fatal): #{inspect({kind, reason})}"
      )

      {:accept, :unchecked}
  end

  defp prior_replies(payload) do
    channel = Map.get(payload, :channel)
    conversation = Map.get(payload, :conversation_id) || Map.get(payload, :sender_id)

    if not is_nil(channel) and not is_nil(conversation) and
         Crane.Channels.ConversationHistory.enabled?(channel) do
      channel
      |> Crane.Channels.ConversationHistory.recent(conversation)
      |> Enum.filter(&(&1["role"] == "assistant"))
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("llm_react.prior_replies", e)
      []
  catch
    kind, reason ->
      Crane.FailSoft.record("llm_react.prior_replies", {kind, reason})
      []
  end

  defp rework_allowed?(payload, step) do
    Application.get_env(:crane, :report_check_rework, true) and
      not Map.get(payload, :report_rework, false) and
      step < Map.get(payload, :max_steps, 0)
  end

  @doc false
  def rework_decision(payload, step, {:contradicted, _} = verdict) do
    cond do
      rework_allowed?(payload, step) ->
        {:rework, verdict}

      true ->
        {:accept, verdict}
    end
  end

  def rework_decision(_payload, _step, verdict), do: {:accept, verdict}

  @doc false
  def read_only_tool?(tool) when is_binary(tool), do: read_only_tool?(tool, %{})

  def read_only_tool?(_), do: false

  @doc false
  def read_only_tool?(tool, params) when is_binary(tool) and is_map(params) do
    case ExpertiseDirectoryServer.resolve_tool_module(tool) do
      nil -> false
      module -> Crane.Tool.Manifest.read_only?(Crane.Tool.Manifest.of(module), params)
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def read_only_tool?(_, _), do: false

  defp admitted_for_report?(job_id, tool, payload) do
    deny_tools =
      case Map.get(payload, :constraints) do
        %{} = c -> Map.get(c, "deny_tools", []) || []
        _ -> []
      end

    ExpertiseDirectoryServer.tool_registered?(tool) and
      tool not in deny_tools and
      not match?({:deny, _, _}, gate_decision(job_id, tool, %{}, payload))
  end

  defp verdict_label({:contradicted, _}), do: "contradicted"
  defp verdict_label({:grounded, _}), do: "grounded"
  defp verdict_label({:unverified, _}), do: "unverified"
  defp verdict_label(_), do: "unchecked"

  defp rework_report(job_id, parsed, payload, step, verdict, current_call) do
    message = ReportCheck.rework_message(verdict)
    evidence = ReportCheck.evidence_lines(verdict)

    Logger.info(
      "[llm_react] #{job_id} step #{step}: done report contradicted by the job's own record — rework (#{Enum.join(evidence, "; ")})"
    )

    EventLog.append("job:#{job_id}", "report_rework", %{
      step: step,
      status: DoneStatus.normalize(parsed.params),
      evidence: evidence,
      budget: "report",
      kinds: ReportCheck.verdict_kinds(verdict)
    })

    ContextBuffer.push(
      job_id,
      "observation",
      %{ok: false, failure_class: :contradicted_report, error: message, recovery: :rework},
      %{
        step: step,
        tool_name: "done",
        failure_class: :contradicted_report,
        recovered: false,
        expected_outcome: parsed.thought,
        actual_outcome: "failure:contradicted_report",
        report_verdict: "contradicted",
        report_evidence: evidence
      }
    )

    {:continue, %{payload | last_tool_call: current_call} |> Map.put(:report_rework, true)}
  end

  @doc false
  def pending_correction({:accept, _} = review, job_id, status, payload, step) do
    with true <- Application.get_env(:crane, :correction_rework, true),
         false <- Map.get(payload, :correction_reworked, false),
         true <- step < Map.get(payload, :max_steps, 0),
         %{} = pending <- Crane.Jobs.PendingCorrection.find(ContextBuffer.get(job_id), status) do
      {:correct, pending}
    else
      _ -> review
    end
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} pending-correction check crashed (non-fatal): #{Exception.message(e)}"
      )

      review
  end

  def pending_correction(review, _job_id, _status, _payload, _step), do: review

  defp rework_correction(job_id, parsed, payload, step, pending, current_call) do
    message = Crane.Jobs.PendingCorrection.rework_message(pending)
    evidence = Crane.Jobs.PendingCorrection.evidence_line(pending)

    Logger.info(
      "[llm_react] #{job_id} step #{step}: ending leaves a tool's correction unapplied — rework (#{evidence})"
    )

    EventLog.append("job:#{job_id}", "correction_rework", %{
      step: step,
      status: DoneStatus.normalize(parsed.params),
      tool: pending.tool,
      refused_at_step: pending.step,
      evidence: [evidence]
    })

    ContextBuffer.push(
      job_id,
      "observation",
      %{ok: false, failure_class: :pending_correction, error: message, recovery: :rework},
      %{
        step: step,
        tool_name: "done",
        failure_class: :pending_correction,
        recovered: false,
        expected_outcome: parsed.thought,
        actual_outcome: "failure:pending_correction"
      }
    )

    {:continue, %{payload | last_tool_call: current_call} |> Map.put(:correction_reworked, true)}
  end

  @doc false
  def park_decision(job_id, status, result_text, verdict, payload) do
    with true <- Application.get_env(:crane, :park_and_resume, true),
         parent when is_binary(parent) and parent != "" <- payload.parent_job,
         false <- DoneStatus.claims_completion?(status),
         false <- verdict_label(verdict) == "contradicted",
         true <- payload.parks < Application.get_env(:crane, :park_max_per_job, 2),
         question when is_binary(question) <- Crane.Needs.question_in(result_text),
         true <- parent_worker_alive?(parent) do
      {:park, question}
    else
      _ -> nil
    end
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} park decision crashed (non-fatal): #{Exception.message(e)}"
      )

      nil
  catch
    :exit, _ -> nil
  end

  defp parent_worker_alive?(parent_job_id) do
    case Registry.lookup(Crane.JobRegistry, parent_job_id) do
      [{pid, _}] -> Process.alive?(pid)
      _ -> false
    end
  end

  defp initiate_park(job_id, parsed, payload, step, status, result_text, verdict, question) do
    park_state = %{
      thought: parsed.thought,
      params: parsed.params,
      status: status,
      result_text: result_text,
      verdict: verdict,
      step: step
    }

    Logger.info(
      "[llm_react] #{job_id} step #{step}: honest ending asks its requester — parking instead of ending (\"#{String.slice(question, 0, 120)}\")"
    )

    payload = %{payload | park_state: park_state, parks: payload.parks + 1}
    {:park, %{question: question, parent_job: payload.parent_job}, payload}
  end

  @doc false
  def await_decision(job_id, status, verdict, payload) do
    with true <- Application.get_env(:crane, :await_async_completion, true),
         false <- DoneStatus.claims_completion?(status),
         false <- verdict_label(verdict) == "contradicted",
         true <- payload.awaits < Application.get_env(:crane, :await_max_per_job, 3),
         groups when map_size(groups) > 0 <- Crane.Jobs.AwaitWatchers.awaitable(job_id, payload),
         [_ | _] = handles <- groups |> Map.values() |> List.flatten() |> Enum.uniq() do
      {:await, handles, groups}
    else
      _ -> nil
    end
  rescue
    e ->
      Logger.warning(
        "[llm_react] #{job_id} await decision crashed (non-fatal): #{Exception.message(e)}"
      )

      nil
  catch
    :exit, _ -> nil
  end

  defp initiate_await(
         job_id,
         parsed,
         payload,
         step,
         status,
         result_text,
         verdict,
         handles,
         groups
       ) do
    park_state = %{
      thought: parsed.thought,
      params: parsed.params,
      status: status,
      result_text: result_text,
      verdict: verdict,
      step: step
    }

    Logger.info(
      "[llm_react] #{job_id} step #{step}: honest ending awaits #{length(handles)} " <>
        "running operation(s) — parking until they finish (#{Enum.join(handles, ", ")})"
    )

    payload = %{payload | park_state: park_state, awaits: payload.awaits + 1}
    {:await, %{handles: handles, status: status, watchers: groups}, payload}
  end

  @doc false
  def finish_from_park(job_id, payload) do
    %{
      thought: thought,
      params: params,
      status: status,
      result_text: result_text,
      verdict: verdict,
      step: step
    } = payload.park_state

    accept_done(
      job_id,
      thought,
      params,
      payload,
      payload.recovery_budget,
      step,
      status,
      result_text,
      verdict
    )
  end

  defp accept_done(
         job_id,
         thought,
         done_params,
         payload,
         budget,
         step,
         status,
         result_text,
         verdict
       ) do
    report_numbers = report_numbers(job_id, payload, result_text, status, step)
    {done_params, result_text} = check_sources(job_id, payload, done_params, result_text)
    report_verdict = verdict_label(verdict)
    report_evidence = ReportCheck.evidence_lines(verdict)
    report_note = if report_verdict == "contradicted", do: ReportCheck.disclosure(verdict)

    ContextBuffer.push(job_id, "observation", %{ok: true, value: done_params}, %{
      step: step,
      tool_name: "done",
      failure_class: nil,
      recovered: false,
      expected_outcome: thought,
      actual_outcome: DoneStatus.actual_outcome(status),
      done_status: status,
      report_verdict: report_verdict,
      report_evidence: report_evidence,
      report_numbers: report_numbers,
      report_note: report_note,
      clarification: Crane.ClarificationRouter.pending(job_id)
    })

    EventLog.append("job:#{job_id}", "done", %{
      status: status,
      step: step,
      result_chars: String.length(result_text),
      report_verdict: report_verdict,
      report_kind: ReportCheck.verdict_kind(verdict),
      report_kinds: ReportCheck.verdict_kinds(verdict)
    })

    if report_verdict == "contradicted" do
      maybe_flag_contradicted_report(
        job_id,
        step,
        Map.get(payload, :actor_id),
        status,
        report_evidence,
        ReportCheck.verdict_kind(verdict)
      )
    end

    save_slot_on_completion(job_id)
    verified = verify_completion(job_id, step, budget, payload, status, verdict)
    ContextBuffer.snapshot(job_id)

    {:done,
     %{
       job_id: job_id,
       steps: step,
       result: result_text,
       status: status,
       verified: verified,
       remaining: stated_ending(done_params, status, :remaining),
       missing: stated_ending(done_params, status, :missing),
       blocked_on: stated_ending(done_params, status, :blocked_on),
       review: review_verdict(done_params, payload)
     }}
  end

  defp review_verdict(params, payload) do
    if is_binary(Map.get(payload, :orchestrator_review)),
      do: DoneStatus.review_verdict(params),
      else: nil
  end

  @doc false
  def review_verdict_missing?(params, payload, step) do
    is_binary(Map.get(payload, :orchestrator_review)) and
      Application.get_env(:crane, :plan_review_rework, true) and
      not Map.get(payload, :review_reworked, false) and
      step < Map.get(payload, :max_steps, 0) and
      DoneStatus.review_verdict(params) == nil
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp rework_review(job_id, parsed, payload, step, status, current_call) do
    message = Crane.Orchestrator.PlanReview.rework_message()

    Logger.info(
      "[llm_react] #{job_id} step #{step}: plan review ended without a verdict (status #{status}) — rework"
    )

    EventLog.append("job:#{job_id}", "review_verdict_missing", %{
      step: step,
      status: status,
      sub_goal: Map.get(payload, :orchestrator_review),
      result_chars: parsed.params |> Map.get("result", "") |> to_string() |> String.length()
    })

    ContextBuffer.push(
      job_id,
      "observation",
      %{ok: false, failure_class: :verdict_missing, error: message, recovery: :rework},
      %{
        step: step,
        tool_name: "done",
        failure_class: :verdict_missing,
        recovered: false,
        expected_outcome: parsed.thought,
        actual_outcome: "failure:verdict_missing"
      }
    )

    {:continue, %{payload | last_tool_call: current_call} |> Map.put(:review_reworked, true)}
  end

  @doc false
  def petition_passed_unclaimed?(job_id, payload, status, step) do
    with true <- Application.get_env(:crane, :petition_passed_rework, true),
         false <- Map.get(payload, :petition_reworked, false),
         false <- DoneStatus.claims_completion?(status),
         true <- step < Map.get(payload, :max_steps, 0),
         %{petition_passed: %{pipeline: pipeline}} when is_binary(pipeline) <-
           safe_job_meta(job_id),
         {:ok, %{status: :passed, claimed: false}} <- Crane.Mandate.Petition.lifecycle(pipeline) do
      true
    else
      _ -> false
    end
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp safe_job_meta(job_id) do
    case ContextBuffer.get_job_meta(job_id) do
      %{} = meta -> meta
      _ -> %{}
    end
  end

  @doc false
  def dialogue_result_missing?(params, payload, step) do
    Map.get(payload, :dialogue) == true and
      Application.get_env(:crane, :dialogue_empty_result_rework, true) and
      not Map.get(payload, :empty_result_reworked, false) and
      not is_map(Map.get(payload, :closing)) and
      step < Map.get(payload, :max_steps, 0) and
      params |> Map.get("result", "") |> result_blank?()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp result_blank?(r) when is_binary(r), do: String.trim(r) == ""
  defp result_blank?(nil), do: true
  defp result_blank?(_), do: false
  @doc false
  def dialogue_result_cut?(parsed, payload, step) do
    Map.get(parsed, :result_unterminated, false) == true and
      Map.get(payload, :dialogue) == true and
      Application.get_env(:crane, :dialogue_empty_result_rework, true) and
      not Map.get(payload, :empty_result_reworked, false) and
      not is_map(Map.get(payload, :closing)) and
      step < Map.get(payload, :max_steps, 0)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @cut_result_mark "\n\n[cut off here — the model's output ended before this reply did; its end is missing]"

  @doc false
  def cut_result_mark, do: @cut_result_mark

  defp mark_cut_result(%{params: %{"result" => r} = params} = parsed) when is_binary(r) do
    if Map.get(parsed, :result_unterminated, false) == true,
      do: %{parsed | params: Map.put(params, "result", r <> @cut_result_mark)},
      else: parsed
  end

  defp mark_cut_result(parsed), do: parsed

  @doc false
  def stringify_done_result(%{params: %{"result" => r} = params} = parsed)
      when not is_binary(r) and not is_nil(r) do
    text =
      cond do
        is_map(r) or is_list(r) ->
          case Jason.encode(r, pretty: true) do
            {:ok, json} -> json
            _ -> inspect(r, limit: :infinity, printable_limit: :infinity)
          end

        true ->
          to_string(r)
      end

    %{parsed | params: Map.put(params, "result", text)} |> Map.put(:result_stringified, true)
  rescue
    _ -> parsed
  end

  def stringify_done_result(parsed), do: parsed

  @doc false
  def empty_result_rework_message(:cut, chars) do
    "Your `done` was cut off before it ended: your output stopped after about #{chars} characters of the reply, " <>
      "inside params.result, so the sender would receive a reply with its end missing. Call done again now with " <>
      "your complete reply to the sender as the string in params.result, shorter than the one that was cut so " <>
      "that it fits (inside that string, write a double quote as \\\" and a line break as \\n)."
  end

  @doc false
  def empty_result_rework_message(undecodable?) do
    why =
      if undecodable?,
        do:
          " Your last reply was not valid JSON, so its params could not be read and the answer you wrote in it was lost.",
        else: ""

    "Your `done` reached the runtime with no `result` text, so the sender would receive nothing but " <>
      "\"(done, but no result text was produced)\"." <>
      why <>
      " Call done again now, with your complete reply to the sender as the string in params.result " <>
      "(inside that string, write a double quote as \\\" and a line break as \\n)."
  end

  defp rework_empty_result(job_id, parsed, payload, step, status, current_call) do
    undecodable? = Map.get(parsed, :params_undecodable, false) == true
    cut? = Map.get(parsed, :result_unterminated, false) == true
    cut_chars = parsed.params |> Map.get("result", "") |> to_string() |> String.length()

    message =
      if cut?,
        do: empty_result_rework_message(:cut, cut_chars),
        else: empty_result_rework_message(undecodable?)

    Logger.info(
      "[llm_react] #{job_id} step #{step}: dialogue done with #{if cut?, do: "a cut-off", else: "no"} result text (status #{status}, params_undecodable #{undecodable?}) — rework"
    )

    EventLog.append("job:#{job_id}", "dialogue_result_missing", %{
      step: step,
      status: status,
      params_undecodable: undecodable?,
      result_cut: cut?,
      result_chars: cut_chars,
      param_keys: parsed.params |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort()
    })

    ContextBuffer.push(
      job_id,
      "observation",
      %{ok: false, failure_class: :result_missing, error: message, recovery: :rework},
      %{
        step: step,
        tool_name: "done",
        failure_class: :result_missing,
        recovered: false,
        expected_outcome: parsed.thought,
        actual_outcome: "failure:result_missing"
      }
    )

    {:continue,
     %{payload | last_tool_call: current_call} |> Map.put(:empty_result_reworked, true)}
  end

  @parse_repairs [
    fence_kept: "fence_kept",
    params_repaired: "params_repaired",
    params_salvaged: "result_salvaged",
    result_unterminated: "result_unterminated",
    first_object_kept: "first_object_kept",
    params_misnested: "params_misnested"
  ]

  @doc false
  def parse_repairs(parsed) do
    for {mark, name} <- @parse_repairs, Map.get(parsed, mark, false) == true, do: name
  end

  defp note_reply_parse_repaired(job_id, parsed, step) do
    case parse_repairs(parsed) do
      [] ->
        :ok

      repairs ->
        EventLog.append("job:#{job_id}", "reply_parse_repaired", %{
          step: step,
          tool: parsed.tool,
          repairs: repairs,
          result_chars:
            parsed.params
            |> Map.get("result")
            |> then(&if is_binary(&1), do: String.length(&1), else: nil)
        })
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_params_undecodable(job_id, parsed, step) do
    if Map.get(parsed, :params_undecodable, false) == true do
      EventLog.append("job:#{job_id}", "params_undecodable", %{step: step, tool: parsed.tool})
    end

    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp rework_petition(job_id, parsed, payload, step, status, current_call) do
    pipeline = get_in(safe_job_meta(job_id), [:petition_passed, :pipeline])

    message =
      "Your own mandate petition #{pipeline} PASSED and is still unclaimed, so this ending " <>
        "(status #{status}) is premature: call request_mandate with action='claim' and " <>
        "pipeline '#{pipeline}', then retry the call you petitioned for with the SAME parameters, " <>
        "and only then call done with what actually happened. This is told once."

    Logger.info(
      "[llm_react] #{job_id} step #{step}: ending over a passed, unclaimed petition #{pipeline} — rework"
    )

    EventLog.append("job:#{job_id}", "petition_passed_rework", %{
      step: step,
      status: status,
      pipeline: pipeline
    })

    ContextBuffer.push(
      job_id,
      "observation",
      %{ok: false, failure_class: :petition_unclaimed, error: message, recovery: :rework},
      %{
        step: step,
        tool_name: "done",
        failure_class: :petition_unclaimed,
        recovered: false,
        expected_outcome: parsed.thought,
        actual_outcome: "failure:petition_unclaimed"
      }
    )

    {:continue, %{payload | last_tool_call: current_call} |> Map.put(:petition_reworked, true)}
  end

  defp stated_ending(params, status, key) do
    if DoneStatus.claims_completion?(status), do: nil, else: DoneStatus.stated(params, key)
  end

  @doc false
  def pre_work_decline?(job_id, params, payload, status, step) do
    is_binary(Map.get(payload, :orchestrator_sub_goal)) and status == "blocked" and
      step <= 1 and DoneStatus.stated(params, :missing) != nil and
      not Enum.any?(ContextBuffer.get(job_id), fn t ->
        t.role == "tool_call" and Map.get(t.meta || %{}, :tool_name) not in [nil, "done"]
      end)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc false
  def report_numbers(job_id, payload, result_text, status, step) do
    if Application.get_env(:crane, :number_provenance_mode, :observe) == :off do
      nil
    else
      analysis =
        NumberProvenance.analyse(
          ContextBuffer.get(job_id),
          Map.get(payload, :goal),
          result_text,
          status
        )

      EventLog.append(
        "job:#{job_id}",
        "numbers_unsourced",
        NumberProvenance.event_payload(analysis, job_id, step)
      )

      analysis
    end
  rescue
    _ -> nil
  end

  defp check_sources(job_id, payload, done_params, result_text) do
    actor_id = Map.get(payload, :actor_id)

    case Crane.SourceClaims.annotate_done(actor_id, result_text, ContextBuffer.get(job_id)) do
      {:ok, annotated, report} ->
        Crane.SourceClaims.record(job_id, actor_id, report)

        params =
          if is_map(done_params), do: Map.put(done_params, "result", annotated), else: done_params

        {params, annotated}

      :skip ->
        {done_params, result_text}
    end
  end

  defp maybe_flag_contradicted_report(job_id, steps_run, actor_id, status, evidence, kind) do
    try do
      GapDetector.detect(%{
        actor_id: actor_id || "llm_react",
        gap_type: :contradicted_report,
        kind: kind,
        severity: :high,
        detecting_actor: "report_check",
        detecting_job: job_id,
        evidence:
          "Job ended after #{steps_run} step(s) with status \"#{status}\" whose report is contradicted " <>
            "by its own trajectory: " <> Enum.join(evidence, "; "),
        section: nil,
        proposed_fix: nil
      })
    rescue
      e ->
        Logger.warning(
          "[llm_react] #{job_id} report-check gap detection crashed (non-fatal): #{Exception.message(e)}"
        )
    catch
      kind, caught_reason ->
        Logger.warning(
          "[llm_react] #{job_id} report-check gap detection failed (non-fatal): #{inspect({kind, caught_reason})}"
        )
    end
  end

  defp maybe_flag_unverified_completion(job_id, steps_run, actor_id, reason, kind) do
    try do
      GapDetector.detect(%{
        actor_id: actor_id || "llm_react",
        gap_type: :unverified_completion,
        kind: kind,
        severity: :high,
        detecting_actor: "verification_gate",
        detecting_job: job_id,
        evidence:
          "Job completed after #{steps_run} step(s) with no fresh verification evidence: #{reason}",
        section: nil,
        proposed_fix: nil
      })
    rescue
      e ->
        Logger.warning(
          "[llm_react] #{job_id} verification-gate detection crashed (non-fatal): #{Exception.message(e)}"
        )
    catch
      kind, caught_reason ->
        Logger.warning(
          "[llm_react] #{job_id} verification-gate detection failed (non-fatal): #{inspect({kind, caught_reason})}"
        )
    end
  end

  defp check_completion(%{completion_condition: nil}, _tool, _obs), do: false

  defp check_completion(%{completion_condition: {:file_exists, path}}, "file_write", _obs) do
    case File.exists?(path) do
      true -> true
      false -> false
    end
  end

  defp check_completion(%{completion_condition: {:tools_called, required}}, tool, _obs) do
    tool in required and List.last(required) == tool
  end

  defp check_completion(%{completion_condition: {:result_type, :number}}, _tool, %{value: v})
       when is_number(v),
       do: true

  defp check_completion(%{completion_condition: {:position_cast, pipeline}}, "cast_position", %{
         value: v
       })
       when is_binary(pipeline) and is_map(v) do
    (Map.get(v, :cast) || Map.get(v, "cast")) == true and
      (Map.get(v, :pipeline) || Map.get(v, "pipeline")) == pipeline
  end

  defp check_completion(_payload, _tool, _obs), do: false

  defp apply_plane_params(base_params, job_id, preset, opts) do
    plane_id = Map.get(preset, :plane_id)

    if plane_id && Crane.PlaneOverlay.enforce?() do
      overlay = Crane.PlaneOverlay.effective(plane_id)
      {params, violations} = Crane.PlaneOverlay.params_for(base_params, overlay)

      if params != base_params or violations != [] do
        EventLog.append("job:#{job_id}", "plane_overlay_applied", %{
          mode: "enforce",
          applied: true,
          plane_id: plane_id,
          actor_id: Map.get(preset, :actor_id),
          remote: Keyword.get(opts, :remote, false),
          base_params: inspect(base_params),
          applied_params: inspect(params),
          violations: Enum.map(violations, &inspect/1)
        })
      end

      params
    else
      base_params
    end
  end

  defp preset_to_task_type(:first_step), do: :tool_call
  defp preset_to_task_type(:tool_call), do: :tool_call
  defp preset_to_task_type(:done), do: :done
  defp preset_to_task_type(:recovery), do: :tool_call
  defp preset_to_task_type(:reasoning), do: :reasoning
  defp preset_to_task_type(_), do: :default

  defp local_slots? do
    Crane.Routing.uses_local_backend?()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp save_slot_on_completion(job_id) do
    if local_slots?() do
      case LlmAdapter.slot_save() do
        :ok -> Logger.info("[llm_react] #{job_id} slot saved for next job")
        {:error, _} -> :ok
      end
    end

    try do
      case TrajectoryExtractor.record_abstract_state(job_id) do
        {:ok, _} -> :ok
        {:error, _} -> :ok
      end
    rescue
      e ->
        Logger.warning(
          "[llm_react] #{job_id} abstract state recording crashed: #{Exception.message(e)}"
        )
    catch
      kind, reason ->
        Logger.warning(
          "[llm_react] #{job_id} abstract state recording failed: #{inspect({kind, reason})}"
        )
    end
  end

  @doc false
  def normalize_payload(p) do
    %{
      step: Map.get(p, :step, Map.get(p, "step", 0)),
      max_steps: Map.get(p, :max_steps, Map.get(p, "max_steps", 10)),
      goal: Map.get(p, :goal, Map.get(p, "goal", "No goal specified")),
      recovery_budget:
        normalize_budget(
          Map.get(p, :recovery_budget, Map.get(p, "recovery_budget", @default_budget))
        ),
      actor_id:
        Map.get(
          p,
          :actor_id,
          Map.get(p, "actor_id", Map.get(p, :delegate_actor, Map.get(p, "delegate_actor", nil)))
        ),
      last_tool_call: Map.get(p, :last_tool_call, nil),
      closing: Map.get(p, :closing, nil),
      tools_used: Map.get(p, :tools_used, []),
      gap_triage: Map.get(p, :gap_triage, Map.get(p, "gap_triage", nil)),
      code_reading: Map.get(p, :code_reading, Map.get(p, "code_reading", nil)) == true,
      trace_activation: Map.get(p, :trace_activation, Map.get(p, "trace_activation", nil)),
      no_progress_count: Map.get(p, :no_progress_count, 0),
      last_obs_fp: Map.get(p, :last_obs_fp, nil),
      identical_call_streak: Map.get(p, :identical_call_streak, 0),
      path_misses: Map.get(p, :path_misses, %{}),
      name_misses: Map.get(p, :name_misses, %{}),
      same_tool_streak: Map.get(p, :same_tool_streak, 0),
      same_tool_params: Map.get(p, :same_tool_params, []),
      report_rework: Map.get(p, :report_rework, false),
      correction_reworked: Map.get(p, :correction_reworked, false),
      review_reworked: Map.get(p, :review_reworked, false),
      petition_reworked: Map.get(p, :petition_reworked, false),
      empty_result_reworked: Map.get(p, :empty_result_reworked, false),
      parent_job: Map.get(p, :parent_job, Map.get(p, "parent_job", nil)),
      operator_store_scope:
        Map.get(p, :operator_store_scope, Map.get(p, "operator_store_scope", nil)),
      park_state: Map.get(p, :park_state, nil),
      parks: Map.get(p, :parks, 0),
      park_expired: Map.get(p, :park_expired, false),
      awaits: Map.get(p, :awaits, 0),
      completion_condition:
        Map.get(p, :completion_condition, Map.get(p, "completion_condition", nil)),
      last_result: Map.get(p, :last_result, nil),
      channel: Map.get(p, :channel, Map.get(p, "channel", nil)),
      dialogue: Map.get(p, :dialogue, Map.get(p, "dialogue", false)),
      conversation_id: Map.get(p, :conversation_id, Map.get(p, "conversation_id", nil)),
      constraints: Map.get(p, :constraints, Map.get(p, "constraints", %{})),
      restricted_tool_calls:
        Map.get(p, :restricted_tool_calls, Map.get(p, "restricted_tool_calls", 0)),
      tool_call_counts: Map.get(p, :tool_call_counts, Map.get(p, "tool_call_counts", %{})),
      dependency_results: Map.get(p, :dependency_results, Map.get(p, "dependency_results", nil)),
      initiative_context: Map.get(p, :initiative_context, Map.get(p, "initiative_context", nil)),
      fork_seed: Map.get(p, :fork_seed, Map.get(p, "fork_seed", nil)),
      phase_fork_meta: Map.get(p, :phase_fork_meta, Map.get(p, "phase_fork_meta", nil)),
      fork_lineage: Map.get(p, :fork_lineage, Map.get(p, "fork_lineage", nil)),
      fanout_depth:
        case Map.get(p, :fanout_depth, Map.get(p, "fanout_depth", 0)) do
          d when is_integer(d) and d >= 0 -> d
          _ -> 0
        end,
      completed_effects:
        Map.get(p, :completed_effects, Map.get(p, "completed_effects", [])) || [],
      open_obligations: Map.get(p, :open_obligations, Map.get(p, "open_obligations", [])) || [],
      delegation_depth:
        case Map.get(p, :delegation_depth, Map.get(p, "delegation_depth", 0)) do
          d when is_integer(d) and d >= 0 -> d
          _ -> 0
        end,
      root_goal:
        case Map.get(p, :root_goal, Map.get(p, "root_goal", nil)) do
          g when is_binary(g) and g != "" -> g
          _ -> nil
        end,
      correlation_root:
        case Map.get(p, :correlation_root, Map.get(p, "correlation_root", nil)) do
          r when is_binary(r) and r != "" -> r
          _ -> nil
        end,
      correlation_id: Map.get(p, :correlation_id, Map.get(p, "correlation_id", nil)),
      orchestrator_initiative:
        Map.get(p, :orchestrator_initiative, Map.get(p, "orchestrator_initiative", nil)),
      orchestrator_sub_goal:
        Map.get(p, :orchestrator_sub_goal, Map.get(p, "orchestrator_sub_goal", nil)),
      orchestrator_review:
        Map.get(p, :orchestrator_review, Map.get(p, "orchestrator_review", nil)),
      plane_id: Map.get(p, :plane_id, Map.get(p, "plane_id", nil)),
      roles: normalize_roles(Map.get(p, :roles, Map.get(p, "roles", []))),
      topic_id: Map.get(p, :topic_id, Map.get(p, "topic_id", nil)),
      routing_profile:
        Crane.Routing.parse_profile(
          Map.get(p, :routing_profile, Map.get(p, "routing_profile", nil))
        ),
      attribution:
        normalize_attribution(Map.get(p, :attribution, Map.get(p, "attribution", nil))),
      probe_grant:
        case Map.get(p, :probe_grant, Map.get(p, "probe_grant", nil)) do
          id when is_binary(id) and id != "" -> id
          _ -> nil
        end,
      as_of: Crane.Jobs.AsOf.parse(Map.get(p, :as_of, Map.get(p, "as_of", nil))),
      request_turns: Map.get(p, :request_turns, Map.get(p, "request_turns", nil)),
      investigation: Map.get(p, :investigation, Map.get(p, "investigation", nil)),
      ledger_disposition: Map.get(p, :ledger_disposition, Map.get(p, "ledger_disposition", nil)),
      routine_tier: Map.get(p, :routine_tier, Map.get(p, "routine_tier", nil)),
      routine_tier_from: Map.get(p, :routine_tier_from, Map.get(p, "routine_tier_from", nil))
    }
  end

  defp normalize_attribution(nil), do: nil

  defp normalize_attribution(att) when is_map(att) do
    role = Map.get(att, :role, Map.get(att, "role"))
    channel = Map.get(att, :channel, Map.get(att, "channel"))

    role = if is_binary(role), do: String.to_existing_atom(role), else: role

    %{role: role, channel: channel}
  end

  defp normalize_attribution(_), do: nil

  defp record_routing_outcome(job_id, tool_name, routed_actor, observation) do
    outcome =
      case observation do
        %{ok: true, recovered: true} -> :partial
        %{ok: true} -> :success
        %{ok: false} -> :failure
        _ -> :partial
      end

    EventLog.append("job:#{job_id}", "actor_route", %{
      tool: tool_name,
      routed_to: routed_actor,
      outcome: outcome,
      credibility:
        if(routed_actor,
          do: ExpertiseDirectoryServer.get_credibility(routed_actor, tool_name),
          else: nil
        )
    })

    if routed_actor do
      ExpertiseDirectoryServer.record_outcome(routed_actor, tool_name, outcome)
    end
  end

  @structural_failure_classes [:schema, :not_found, :malformed_output]

  defp maybe_detect_tool_gap(job_id, tool_name, routed_actor, observation, payload) do
    failure_class = Map.get(observation, :failure_class)

    if Map.get(observation, :ok) == false and failure_class in @structural_failure_classes do
      try do
        GapDetector.detect(%{
          actor_id: routed_actor || tool_name,
          gap_type: :execution_failure,
          severity: :low,
          detecting_actor: payload.actor_id || "llm_react",
          detecting_job: job_id,
          evidence:
            "Tool '#{tool_name}' failed with #{failure_class}: #{inspect(Map.get(observation, :error))}",
          section: nil,
          proposed_fix: nil
        })
      rescue
        e ->
          Logger.warning(
            "[llm_react] #{job_id} gap detection crashed (non-fatal): #{Exception.message(e)}"
          )
      catch
        kind, reason ->
          Logger.warning(
            "[llm_react] #{job_id} gap detection failed (non-fatal): #{inspect({kind, reason})}"
          )
      end
    end
  end

  defp record_tool_usage(job_id, tool_name, actor_id) do
    EventLog.append(@tool_usage_stream, "tool_dispatched", %{
      actor_id: actor_id,
      tool_name: tool_name,
      job_id: job_id
    })
  end

  defp record_tool_failure(job_id, tool_name, actor_id, observation) when is_map(observation) do
    if Map.get(observation, :ok) == false do
      EventLog.append(@tool_failure_stream, "tool_failed", %{
        actor_id: actor_id,
        tool_name: tool_name,
        job_id: job_id,
        failure_class: to_string(Map.get(observation, :failure_class, :unknown))
      })
    else
      :ok
    end
  end

  defp maybe_phase_shadow(job_id, parsed, payload, step) do
    if Crane.PhaseShadow.enabled?() do
      Crane.PhaseShadow.observe(job_id, %{
        scope: payload[:correlation_id] || job_id,
        actor: payload[:actor_id] || "unknown",
        step: step,
        thought: parsed.thought,
        tool: parsed.tool,
        params: parsed.params,
        phase: parsed[:phase],
        turns: ContextBuffer.get(job_id)
      })
    end

    :ok
  rescue
    e ->
      Logger.debug(
        "[llm_react] #{job_id} phase shadow failed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.debug(
        "[llm_react] #{job_id} phase shadow failed (non-fatal): #{inspect({kind, reason})}"
      )

      :ok
  end

  defp maybe_inline_annotation(job_id, parsed, payload, step) do
    Crane.Jobs.InlineAnnotation.observe(
      job_id,
      %{channel: Map.get(payload, :channel), actor_id: Map.get(payload, :actor_id)},
      step,
      parsed.thought
    )

    :ok
  rescue
    e ->
      Logger.debug(
        "[llm_react] #{job_id} inline annotation failed (non-fatal): #{Exception.message(e)}"
      )

      :ok
  catch
    kind, reason ->
      Logger.debug(
        "[llm_react] #{job_id} inline annotation failed (non-fatal): #{inspect({kind, reason})}"
      )

      :ok
  end

  defp normalize_budget(%{"retries" => r, "replannings" => pl} = m) do
    %{retries: r, replannings: pl, escalations: Map.get(m, "escalations", 1)}
  end

  defp normalize_budget(%{retries: _, replannings: _} = b) do
    Map.put_new(b, :escalations, 1)
  end

  defp normalize_budget(_), do: @default_budget
end
