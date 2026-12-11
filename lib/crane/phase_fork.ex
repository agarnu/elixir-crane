# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhaseFork do
  @moduledoc """
  Forks a continuation job from a dissent record or from in-progress work whose merge window
  was missed. It resolves the record's context reference into reconstructed context chunks,
  materializing a live chunk from the context buffer when needed, and builds the goal, seed
  text, and constraints for the new job. It applies reanimation, lineage, and degenerate-goal
  limits before enqueueing, and logs each fork or refusal. The job itself is started by the
  enqueue function, which defaults to the job queue.
  - fork_from_dissent/2 and fork_from/3 are the entry points.
  - Options: :force skips reanimation limits, :enqueue_fn replaces the enqueue step, and
    :max_steps sets the step budget (default 10).
  - Config :phase_fork_subjob_wip (:allow or :deny) controls forks of sub-job lineage work.
  """

  require Logger

  alias Crane.{ContextHistory, EventLog, PhaseInference}

  @default_max_steps 10
  @max_seed_chars 6_000

  @spec fork_from_dissent(map(), keyword()) ::
          {:ok, map()} | {:error, :no_context_ref | :context_unavailable}
  def fork_from_dissent(dissent, opts \\ []) when is_map(dissent),
    do: fork_from(:dissent_refused, dissent, opts)

  @fork_reasons [:dissent_refused, :merge_window_missed]

  @spec fork_from(:dissent_refused | :merge_window_missed, map(), keyword()) ::
          {:ok, map()} | {:error, :no_context_ref | :context_unavailable}
  def fork_from(reason, record, opts \\ []) when reason in @fork_reasons and is_map(record) do
    scope = Map.get(record, :scope, "unknown")

    with :ok <- reanimation_admit(reason, record, scope, opts),
         {:ok, ref} <- context_ref_of(record),
         {:ok, ref, chunks} <- resolve_context(ref) do
      do_fork(reason, record, ref, chunks, opts)
    else
      {:error, :reanimation_limit} ->
        {:error, :reanimation_limit}

      {:error, err} ->
        EventLog.append("phase:#{scope}", "phase_fork_failed", %{
          fork_reason: reason,
          record_id: record_id(record),
          dissent_id: Map.get(record, :dissent_id),
          reason: err,
          context_ref: Map.get(record, :context_ref)
        })

        Logger.info("[phase_fork] fork refused (#{err}) for #{record_id(record)} (#{reason})")
        {:error, err}
    end
  end

  defp reanimation_admit(reason, record, scope, opts) do
    rid = record_id(record)
    limit = Crane.CascadeLedger.reanimation_limit()
    count = Crane.CascadeLedger.reanimation_count(rid)
    {lineage_key, lineage_count} = lineage_count(reason, record, scope)
    origin_meta = origin_meta_of(record)
    root = correlation_root_of(origin_meta, record)
    root_limit = Crane.CascadeLedger.root_fork_limit()
    root_count = if is_binary(root), do: Crane.CascadeLedger.root_fork_count(root), else: 0

    cond do
      Keyword.get(opts, :force, false) ->
        :ok

      reason == :merge_window_missed and subjob_lineage?(origin_meta) and
          subjob_wip_mode() == :deny ->
        suppress_subjob(reason, scope, rid, origin_meta, root)

      is_binary(root) and root_count >= root_limit ->
        suppress(
          reason,
          scope,
          rid,
          root_count,
          root_limit,
          "fork-root:" <> root,
          "this request's whole tree"
        )

      count >= limit ->
        suppress(reason, scope, rid, count, limit, rid, "this record")

      lineage_count >= limit ->
        suppress(
          reason,
          scope,
          rid,
          lineage_count,
          limit,
          lineage_key,
          "this actor's work on this scope"
        )

      true ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp subjob_wip_mode do
    case Application.get_env(:crane, :phase_fork_subjob_wip, :deny) do
      :allow -> :allow
      _ -> :deny
    end
  end

  defp origin_meta_of(record) do
    case context_ref_of(record) do
      {:ok, %{job_id: job_id}} -> safe_job_meta(job_id) |> Map.put(:job_id, job_id)
      _ -> %{}
    end
  end

  @doc false
  def subjob_lineage?(origin_meta) when is_map(origin_meta),
    do: fork_lineage(origin_meta) == "subjob"

  def subjob_lineage?(_), do: false

  @doc false
  def correlation_root_of(origin_meta, record) do
    origin_meta[:correlation_root] || origin_meta[:correlation_id] ||
      case origin_meta[:job_id] do
        id when is_binary(id) -> "job:" <> id
        _ -> Map.get(record, :correlation_root)
      end
  end

  defp suppress_subjob(reason, scope, rid, origin_meta, root) do
    EventLog.append("phase:#{scope}", "phase_fork_suppressed", %{
      fork_reason: reason,
      record_id: rid,
      reason: :subjob_lineage,
      origin_job: origin_meta[:job_id],
      collector: origin_meta[:parent_job],
      correlation_root: root,
      note:
        "a delegated sub-job's unfinished work is not resurrected as a fork: its requester's join collects what it produced (config :phase_fork_subjob_wip)"
    })

    Logger.info(
      "[phase_fork] REFUSED missed-window fork of #{rid}: origin #{origin_meta[:job_id]} is sub-job lineage " <>
        "(collector #{origin_meta[:parent_job] || "fork ancestor"})"
    )

    {:error, :reanimation_limit}
  end

  defp signal_guard(rid, scope, count) do
    Crane.Governance.CascadeGuard.note_signal(:fork_suppressed, %{
      record_id: rid,
      root: "fork-#{rid}",
      scope: to_string(scope),
      reanimations: count
    })
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp lineage_count(:merge_window_missed, record, scope) do
    key = Crane.CascadeLedger.wip_lineage_key(scope, Map.get(record, :actor, "unknown"))
    {key, Crane.CascadeLedger.reanimation_count(key)}
  rescue
    _ -> {nil, 0}
  catch
    :exit, _ -> {nil, 0}
  end

  defp lineage_count(_reason, _record, _scope), do: {nil, 0}

  defp suppress(reason, scope, rid, count, limit, counted_key, what) do
    EventLog.append("phase:#{scope}", "phase_fork_suppressed", %{
      fork_reason: reason,
      record_id: rid,
      counted_key: counted_key,
      reanimations: count,
      limit: limit,
      note:
        "#{count} unmerged resurrection(s) of #{what} already; re-forking is refused until a merge offer for it is accepted (operator override: force: true)"
    })

    signal_guard(rid, scope, count)

    Logger.warning(
      "[phase_fork] SUPPRESSED re-fork of #{rid} (#{reason}): #{count} unmerged " <>
        "resurrection(s) of #{what} since the last accepted merge (limit #{limit})"
    )

    {:error, :reanimation_limit}
  end

  defp record_id(%{dissent_id: id}) when is_binary(id), do: id

  defp record_id(record),
    do: "wip-#{Map.get(record, :epoch, 0)}-#{Map.get(record, :actor, "unknown")}"

  defp context_ref_of(%{context_ref: %{job_id: job_id, chunk_id: chunk_id} = ref})
       when is_binary(job_id) and is_binary(chunk_id),
       do: {:ok, ref}

  defp context_ref_of(%{context_ref: %{job_id: job_id} = ref}) when is_binary(job_id),
    do: {:ok, ref}

  defp context_ref_of(_), do: {:error, :no_context_ref}

  defp resolve_context(%{chunk_id: chunk_id} = ref) when is_binary(chunk_id) do
    with {:ok, chunks} <- resolve_chunks(ref), do: {:ok, ref, chunks}
  end

  defp resolve_context(%{job_id: job_id} = ref) do
    with {:ok, chunk_id} <- materialize_live_chunk(job_id, ref[:step]),
         {:ok, chunks} <- resolve_chunks(%{job_id: job_id, chunk_id: chunk_id}) do
      step_range = chunks |> List.last() |> Map.get("step_range")

      {:ok, Map.merge(ref, %{chunk_id: chunk_id, step_range: step_range, materialized: true}),
       chunks}
    end
  end

  defp materialize_live_chunk(job_id, step_bound) do
    turns =
      job_id
      |> Crane.ContextBuffer.get()
      |> Enum.reject(&((&1[:role] || &1["role"]) == "context_summary"))
      |> bound_to_step(step_bound)

    case turns do
      [] ->
        {:error, :context_unavailable}

      _ ->
        case ContextHistory.write_chunk(job_id, turns) do
          {:ok, chunk_id} when is_binary(chunk_id) -> {:ok, chunk_id}
          _ -> {:error, :context_unavailable}
        end
    end
  rescue
    _ -> {:error, :context_unavailable}
  end

  defp bound_to_step(turns, step_bound) when is_integer(step_bound) do
    Enum.filter(turns, fn t ->
      case get_in(t, [:meta, :step]) do
        nil -> true
        step -> step <= step_bound
      end
    end)
  end

  defp bound_to_step(turns, _), do: turns

  defp resolve_chunks(%{job_id: job_id, chunk_id: chunk_id}) do
    chunks = ContextHistory.read_all_chunks(job_id)

    case Enum.find_index(chunks, &(&1["chunk_id"] == chunk_id)) do
      nil ->
        {:error, :context_unavailable}

      idx ->
        seed =
          chunks
          |> Enum.take(idx + 1)
          |> Enum.reject(&(&1["chunk_type"] == "gap"))

        if seed == [], do: {:error, :context_unavailable}, else: {:ok, seed}
    end
  rescue
    _ -> {:error, :context_unavailable}
  end

  defp do_fork(reason, record, ref, chunks, opts) do
    scope = Map.get(record, :scope, "unknown")
    turns = chunks |> Enum.flat_map(&(&1["turns"] || [])) |> Enum.map(&normalize_turn/1)
    artifact = PhaseInference.artifact_phase(turns)
    inferred = PhaseInference.infer_current(tool_sequence(turns))

    fork_epoch = (Map.get(record, :epoch) || 0) + 1
    origin_meta = safe_job_meta(ref.job_id)

    completed_effects =
      merge_effects(origin_meta[:completed_effects], Crane.Jobs.EffectLedger.completed(turns))

    origin_dialogue? = origin_meta[:dialogue] == true

    goal =
      case reason do
        :dissent_refused ->
          goal_frame(record, fork_epoch, artifact)

        :merge_window_missed when origin_dialogue? ->
          continuation_goal_frame(record, fork_epoch, Map.put(origin_meta, :job_id, ref.job_id))

        :merge_window_missed ->
          wip_goal_frame(record, fork_epoch, artifact)
      end <>
        lineage_note(fork_lineage(origin_meta)) <>
        Crane.Jobs.EffectLedger.render(completed_effects)

    seed_text = seed_text(record, chunks, ref)
    correlation_id = "fork-#{record_id(record)}"

    correlation_root =
      origin_meta[:correlation_root] || origin_meta[:correlation_id] || "job:#{ref.job_id}"

    case check_degenerate(goal, correlation_root, reason, record, scope) do
      {:error, _} = err ->
        err

      :ok ->
        fork_meta = %{
          scope: scope,
          reason: reason,
          record_id: record_id(record),
          actor: Map.get(record, :actor),
          dissent_id: Map.get(record, :dissent_id),
          from_epoch: Map.get(record, :epoch),
          origin_job_id: ref.job_id,
          origin_dialogue: origin_dialogue?
        }

        payload = %{
          goal: goal,
          fork_seed: seed_text,
          correlation_id: correlation_id,
          correlation_root: correlation_root,
          channel: origin_meta[:channel],
          delegation_depth: origin_depth(origin_meta),
          fork_lineage: fork_lineage(origin_meta),
          operator_store_scope: Crane.DataStore.Access.lineage_scope(origin_meta),
          constraints: fork_constraints(origin_meta[:constraints], ref.job_id, turns),
          phase_fork_meta: fork_meta,
          completed_effects: completed_effects,
          conversation_id: origin_meta[:conversation_id],
          max_steps: Keyword.get(opts, :max_steps, @default_max_steps)
        }

        finish_fork(reason, record, ref, chunks, opts, payload, fork_epoch, artifact, inferred)
    end
  end

  defp finish_fork(reason, record, ref, chunks, opts, payload, fork_epoch, artifact, inferred) do
    scope = Map.get(record, :scope, "unknown")
    goal = payload.goal
    completed_effects = payload.completed_effects

    enqueue = Keyword.get(opts, :enqueue_fn, &default_enqueue/1)

    with {:ok, job_id} <- enqueue.(payload) do
      note_ledger(
        record_id(record),
        goal,
        payload.correlation_root,
        job_id,
        elem(lineage_count(reason, record, scope), 0)
      )

      Crane.PhaseRejoin.note_fork(
        Map.merge(payload.phase_fork_meta, %{job_id: job_id, payload: payload})
      )

      EventLog.append(
        "phase:#{scope}",
        "phase_fork",
        %{
          fork_reason: reason,
          record_id: record_id(record),
          dissent_id: Map.get(record, :dissent_id),
          actor: Map.get(record, :actor),
          fork_job_id: job_id,
          from_epoch: Map.get(record, :epoch),
          to_epoch: fork_epoch,
          phase: artifact,
          inferred_phase: inferred,
          seed_chunks: length(chunks),
          completed_effects: length(completed_effects),
          context_ref: ref
        },
        causation_id: Keyword.get(opts, :causation_id)
      )

      Logger.info(
        "[phase_fork] #{record_id(record)} (#{reason}) → job #{job_id} " <>
          "(epoch #{fork_epoch}, phase #{artifact}, #{length(chunks)} seed chunks)"
      )

      {:ok,
       %{
         job_id: job_id,
         epoch: fork_epoch,
         phase: artifact,
         inferred_phase: inferred,
         seed_chunks: length(chunks),
         goal: goal
       }}
    end
  end

  defp default_enqueue(payload) do
    Crane.JobQueue.enqueue(
      :react,
      %{
        goal: payload.goal,
        fork_seed: payload.fork_seed,
        correlation_id: payload.correlation_id,
        correlation_root: payload.correlation_root,
        channel: payload.channel,
        delegation_depth: payload.delegation_depth,
        operator_store_scope: payload.operator_store_scope,
        constraints: payload[:constraints] || %{},
        phase_fork_meta: payload.phase_fork_meta,
        completed_effects: payload.completed_effects,
        conversation_id: payload[:conversation_id]
      },
      handler: Crane.Jobs.LlmReact,
      max_steps: payload.max_steps,
      correlation_id: payload.correlation_id
    )
  end

  defp check_degenerate(goal, correlation_root, reason, record, scope) do
    case Crane.CascadeLedger.check_spawn(goal, correlation_root) do
      :ok ->
        :ok

      {:degenerate, info} ->
        EventLog.append("phase:#{scope}", "phase_fork_suppressed", %{
          fork_reason: reason,
          record_id: record_id(record),
          reason: :degenerate_goal,
          prior_count: info.count,
          prior_jobs: Enum.map(info.priors, & &1.job_id)
        })

        Logger.warning(
          "[phase_fork] SUPPRESSED fork of #{record_id(record)} (#{reason}): its goal " <>
            "already failed #{info.count}× in-window (degenerate re-spawn)"
        )

        {:error, :degenerate_goal}
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp note_ledger(record_id, goal, correlation_root, job_id, lineage_key) do
    Crane.CascadeLedger.note_fork(record_id)
    if is_binary(lineage_key), do: Crane.CascadeLedger.note_fork(lineage_key)
    if is_binary(correlation_root), do: Crane.CascadeLedger.note_root_fork(correlation_root)
    Crane.CascadeLedger.record_spawn(goal, correlation_root, job_id)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp merge_effects(inherited, own) do
    inherited = if is_list(inherited), do: inherited, else: []

    Enum.uniq_by(inherited ++ own, fn e ->
      {e[:tool] || e["tool"], e[:identity] || e["identity"]}
    end)
  end

  @doc false
  def fork_constraints(constraints, origin_job_id, seed_turns)

  def fork_constraints(c, _origin, _turns) when c in [nil, %{}] or not is_map(c), do: nil

  def fork_constraints(c, origin_job_id, seed_turns) do
    calls = origin_tool_calls(origin_job_id, seed_turns)
    counts = Enum.frequencies(calls)

    c
    |> update_if("max_tool_calls", fn
      n when is_integer(n) -> max(n - length(calls), 0)
      n -> n
    end)
    |> update_if("max_calls_per_tool", fn
      %{} = caps ->
        Map.new(caps, fn
          {tool, n} when is_integer(n) -> {tool, max(n - Map.get(counts, tool, 0), 0)}
          other -> other
        end)

      other ->
        other
    end)
  end

  defp update_if(map, key, fun),
    do: if(Map.has_key?(map, key), do: Map.update!(map, key, fun), else: map)

  defp origin_tool_calls(origin_job_id, seed_turns) do
    all =
      try do
        origin_job_id
        |> ContextHistory.read_all_chunks()
        |> Enum.flat_map(&(&1["turns"] || []))
        |> Enum.map(&normalize_turn/1)
      rescue
        e ->
          Crane.FailSoft.record("phase_fork.origin_tool_calls", e)
          []
      end

    seq = tool_sequence(all)
    seed = tool_sequence(seed_turns)
    if length(seq) >= length(seed), do: seq, else: seed
  end

  @doc false
  def fork_lineage(origin_meta) when is_map(origin_meta) do
    cond do
      is_binary(origin_meta[:parent_job]) -> "subjob"
      origin_meta[:fork_lineage] == "subjob" -> "subjob"
      origin_depth(origin_meta) > 0 -> "subjob"
      true -> "root"
    end
  end

  def fork_lineage(_), do: "root"

  defp lineage_note("subjob"),
    do:
      "\nThis continuation descends from a delegated sub-job: it has no delivery route of its own, " <>
        "so send_media from it is declined (its result is offered back to the scope when it ends) — " <>
        "name the file in done instead."

  defp lineage_note(_), do: ""

  defp origin_depth(origin_meta) do
    case origin_meta[:delegation_depth] do
      d when is_integer(d) and d >= 0 -> d
      _ -> 0
    end
  end

  defp safe_job_meta(job_id) when is_binary(job_id) do
    Crane.ContextBuffer.get_job_meta(job_id) || %{}
  rescue
    e ->
      Crane.FailSoft.record("phase_fork.safe_job_meta", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("phase_fork.safe_job_meta", {:exit, reason})
      %{}
  end

  defp safe_job_meta(_), do: %{}

  @doc false
  def goal_frame(dissent, fork_epoch, phase) do
    evidence =
      case Map.get(dissent, :evidence) do
        nil -> ""
        e -> "\nEVIDENCE RAISED WITH THE DISSENT: #{render(e)}"
      end

    "FORKED FROM DISSENT #{Map.get(dissent, :dissent_id)} " <>
      "(scope #{Map.get(dissent, :scope)}, raised at epoch #{Map.get(dissent, :epoch)}, " <>
      "phase #{Map.get(dissent, :phase)}; this fork runs as epoch #{fork_epoch}, phase #{phase}).\n" <>
      "DISSENT POSITION (verbatim): #{render(Map.get(dissent, :position))}#{evidence}\n" <>
      "Take the dissent position as your working hypothesis. Using the reconstructed " <>
      "context provided, continue the work from that point: verify or refute the " <>
      "position with concrete evidence, then call done with your conclusion."
  end

  @doc false
  def wip_goal_frame(wip, fork_epoch, phase) do
    artifact =
      case Map.get(wip, :artifact) do
        nil -> ""
        a -> "\nIN-PROGRESS ARTIFACT: #{render(a)}"
      end

    "FORKED FROM MISSED MERGE WINDOW (actor #{Map.get(wip, :actor)}, scope #{Map.get(wip, :scope)}; " <>
      "the epoch advanced past #{Map.get(wip, :epoch)} while this work was still in progress at " <>
      "phase #{Map.get(wip, :phase)}; this fork runs as epoch #{fork_epoch}, phase #{phase}).#{artifact}\n" <>
      "Nobody refused this work — the cycle's merge point passed before it was finished, and the " <>
      "group moved on with what it judged good enough for now. Using the reconstructed context " <>
      "provided, keep improving the artifact to completion, then call done with the finished " <>
      "result so a later cycle can evaluate it fresh against then-current consensus."
  end

  @doc false
  def continuation_goal_frame(wip, fork_epoch, origin_meta) do
    origin_job = origin_meta[:job_id] || Map.get(wip, :scope)
    message = Crane.Channels.Intake.original_message(origin_meta[:goal])

    asked =
      case message do
        "" -> ""
        m -> "\nThe sender's message that reply answered was: \"#{clip_turn(m, 400)}\"\n"
      end

    "BACKGROUND CONTINUATION of a chat reply that was already sent (origin job #{origin_job}, " <>
      "actor #{Map.get(wip, :actor)}; the cycle advanced past epoch #{Map.get(wip, :epoch)} while that " <>
      "job was still working; this continuation runs as epoch #{fork_epoch}).#{asked}" <>
      "You are not answering that message — its reply has gone out. Nothing you write in `done` is " <>
      "delivered to anyone. The only things that reach the sender are the EXTERNAL EFFECTS of tools " <>
      "you call (a send_media to this conversation, a submission that completes), and the runtime " <>
      "records those into the conversation transcript by itself. Using the reconstructed context " <>
      "provided, finish any work the reply left pending — a submitted render not yet delivered, a " <>
      "check not yet made — through those tools; do not message, notify or address the sender, and " <>
      "do not repeat an effect the record already shows. Then call done with a one-line summary of " <>
      "what you did and did not do."
  end

  @doc false
  def seed_text(record, chunks, ref) do
    summaries =
      chunks
      |> Enum.map(fn c -> "- #{c["chunk_id"]} [#{c["chunk_type"]}] #{c["summary"]}" end)
      |> Enum.join("\n")

    header =
      "RECONSTRUCTED CONTEXT (forked from #{record_id(record)}, " <>
        "source job #{ref.job_id}, up to chunk #{ref.chunk_id}, steps #{inspect(ref[:step_range])}):\n" <>
        "Chunks:\n#{summaries}\n\nFinal chunk turns:\n"

    turn_lines =
      chunks
      |> List.last()
      |> Map.get("turns", [])
      |> Enum.reject(fn t ->
        t["role"] == "plan" and get_in(t, ["meta", "tool_name"]) == "planning"
      end)
      |> Enum.map(fn t ->
        tool = get_in(t, ["meta", "tool_name"])

        "#{t["role"]}#{if tool, do: "(#{tool})", else: ""}: #{t |> Map.get("content") |> render() |> clip_turn(400)}"
      end)

    kept = keep_newest(turn_lines, @max_seed_chars - String.length(header) - 80)
    omitted = length(turn_lines) - length(kept)

    marker =
      if omitted > 0,
        do: "(#{omitted} earlier turn(s) of this chunk omitted to fit; the newest are below)\n",
        else: ""

    truncate(header <> marker <> Enum.join(kept, "\n"), @max_seed_chars)
  end

  defp keep_newest(lines, budget) do
    lines
    |> Enum.reverse()
    |> Enum.reduce_while({[], 0}, fn line, {acc, used} ->
      cost = String.length(line) + 1

      if used + cost <= budget,
        do: {:cont, {[line | acc], used + cost}},
        else: {:halt, {acc, used}}
    end)
    |> elem(0)
  end

  @doc false
  def clip_turn(s, max) do
    if String.length(s) <= max do
      s
    else
      prefix = String.slice(s, 0, max)

      case Regex.run(~r/\A(.*)[,\s{\[]/su, prefix) do
        [_, kept] when kept != "" -> kept <> " ..."
        _ -> prefix <> "..."
      end
    end
  end

  defp normalize_turn(%{} = t) do
    %{
      role: t["role"] || t[:role],
      content: t["content"] || t[:content],
      meta: t["meta"] || t[:meta] || %{}
    }
  end

  defp normalize_turn(_), do: %{role: nil, content: nil, meta: %{}}

  defp tool_sequence(turns) do
    for %{role: "tool_call", meta: meta} <- turns,
        tn = meta[:tool_name] || meta["tool_name"],
        not is_nil(tn),
        do: tn
  end

  defp render(nil), do: "(none)"
  defp render(v) when is_binary(v), do: v

  defp render(v) do
    case Jason.encode(v) do
      {:ok, json} -> json
      _ -> inspect(v)
    end
  end

  defp truncate(s, max) when byte_size(s) > max, do: String.slice(s, 0, max) <> "..."
  defp truncate(s, _), do: s
end
