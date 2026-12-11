# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.RoutinePrefetch do
  @moduledoc """
  Runs the read-only calls a routine usually makes before a job's first step, then hands their
  results to the job as one envelope. For each routine form whose guard prefix matches the
  goal, it predicts calls from the goal's bound rules, keeps only read-only ones, skips calls
  already made, and runs the rest through a permission-gated tool call. Results are clipped to
  a size limit, recorded in the job's event stream, and injected into the job. Denied, failed,
  or undelivered outcomes are escalated to the agentic path.

  - at_step_one/3 is the entry point and returns :none, {:ran, summaries}, or {:error,
    message}.
  - max_prefetch_calls (default 4) caps the calls made per routine form.
  - max_result_chars (default 4000) caps the rendered size of each result.
  """

  require Logger

  alias Crane.Context.Envelope
  alias Crane.Improvement.{RoutineForm, RoutineProfile}

  @defaults %{max_prefetch_calls: 4, max_result_chars: 4_000}
  @seam "routine_prefetch"

  def params,
    do: Map.merge(@defaults, Map.new(Application.get_env(:crane, :routine_prefetch, [])))

  @spec at_step_one(String.t(), map(), keyword()) ::
          :none | {:ran, [map()]} | {:error, String.t()}
  def at_step_one(job_id, payload, opts \\ []) do
    caller = Crane.Discovery.Habit.caller(field(payload, :actor_id), field(payload, :channel))

    goal = field(payload, :goal) || ""

    case caller
         |> Keyword.get(opts, :keys_fn, &RoutineForm.prefetch_keys/1).()
         |> Enum.filter(&instance?(&1, goal)) do
      [] ->
        :none

      keys ->
        {summaries, _made} =
          keys
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map_reduce(MapSet.new(), fn {key, form}, made ->
            run(job_id, payload, key, form, made, opts)
          end)

        {:ran, summaries}
    end
  rescue
    e ->
      Crane.FailSoft.record("routine_prefetch.at_step_one", e)
      {:error, Exception.message(e)}
  catch
    kind, reason ->
      Crane.FailSoft.record("routine_prefetch.at_step_one", {kind, reason})
      {:error, inspect({kind, reason})}
  end

  defp instance?({_key, form}, goal) do
    case RoutineForm.normalize_guard(Map.get(form, :guard)) do
      %{goal_prefix: prefix} -> String.starts_with?(goal, prefix)
      nil -> false
    end
  end

  defp run(job_id, payload, key, form, already, opts) do
    t0 = System.monotonic_time(:millisecond)
    p = Keyword.get(opts, :params, params())
    append = Keyword.get(opts, :append, &Crane.EventLog.append/3)
    call_fn = Keyword.get(opts, :call_fn, &gated_call/3)
    fallback_fn = Keyword.get(opts, :fallback_fn, &RoutineForm.fallback/3)

    escalate_fn =
      Keyword.get(
        opts,
        :escalate_fn,
        &RoutineForm.escalate(&1, "prefetch", &2, &3, to: "agentic")
      )

    applied_fn = Keyword.get(opts, :applied_fn, &RoutineForm.applied(&1, "prefetch", &2))
    inject_fn = Keyword.get(opts, :inject_fn, &Envelope.inject/2)
    ro_opts = Keyword.take(opts, [:manifest_fn])
    stream = "job:" <> job_id
    applied_fn.(key, job_id)

    %{calls: predicted, capped: capped} =
      RoutineProfile.predict(form.rules, field(payload, :goal) || "")

    readable =
      Enum.filter(predicted, fn c ->
        RoutineProfile.read_only?(%{tool: c.tool, const_params: c.params, bind: nil}, ro_opts)
      end)

    {dup, fresh} = Enum.split_with(readable, &MapSet.member?(already, {&1.tool, &1.params}))
    calls = Enum.take(fresh, p.max_prefetch_calls)

    results =
      Enum.map(calls, fn c ->
        append.(stream, "routine_prefetch_called", %{key: key, tool: c.tool, params: c.params})
        result = call_fn.(job_id, c.tool, c.params)

        case outcome_class(result) do
          :ok -> {c, {:ok, elem(result, 1)}}
          class -> {c, {class, "#{c.tool}: #{failure(result)}"}}
        end
      end)

    ok = for {c, {:ok, v}} <- results, do: {c, render_value(v, p.max_result_chars)}
    missed = for {c, {class, reason}} <- results, class != :ok, do: {c, reason}
    faults = for {_c, {:fault, reason}} <- results, do: reason
    escalated_calls = Enum.count(results, &match?({_, {:escalated, _}}, &1))
    clipped = Enum.count(ok, fn {_, {_, cut?}} -> cut? end)

    injected? =
      case {ok, missed} do
        {[], []} -> false
        _ -> match?({:pushed, _}, inject_fn.(job_id, envelope(key, ok, missed)))
      end

    outcome =
      cond do
        faults != [] ->
          fallback_fn.(key, job_id, hd(faults))
          "fault"

        predicted == [] ->
          escalate_fn.(
            key,
            job_id,
            "no_binding: the guard matched and the rules bound nothing in the goal"
          )

          "escalated"

        calls != [] and ok == [] ->
          escalate_fn.(key, job_id, "all_failed: " <> elem(hd(missed), 1))
          "escalated"

        missed != [] ->
          escalate_fn.(key, job_id, "tool_error: " <> elem(hd(missed), 1))
          "escalated"

        ok != [] and not injected? ->
          escalate_fn.(key, job_id, "not_delivered: the envelope was withheld")
          "escalated"

        true ->
          "covered"
      end

    summary = %{
      key: key,
      predicted: length(predicted),
      capped: capped or length(fresh) > length(calls),
      already_made: length(dup),
      made: length(results),
      injected: if(injected?, do: length(ok), else: 0),
      failed: length(missed),
      escalated: escalated_calls,
      outcome: outcome,
      clipped: clipped,
      ms: System.monotonic_time(:millisecond) - t0,
      scope: Keyword.get_lazy(opts, :scope, fn -> safe_scope(job_id) end)
    }

    append.(stream, "routine_prefetch_ran", summary)
    {summary, Enum.reduce(calls, already, &MapSet.put(&2, {&1.tool, &1.params}))}
  end

  @spec outcome_class(term()) :: :ok | :fault | :escalated
  def outcome_class({:ok, _}), do: :ok
  def outcome_class({:denied, _reason, _text}), do: :fault
  def outcome_class({:error, :permission, _}), do: :fault

  def outcome_class(%{} = row) do
    cond do
      Map.get(row, :denied, Map.get(row, "denied")) == true ->
        :fault

      Map.get(row, :ok, Map.get(row, "ok")) == true ->
        :ok

      to_string(Map.get(row, :failure_class, Map.get(row, "failure_class"))) == "permission" ->
        :fault

      true ->
        :escalated
    end
  end

  def outcome_class(_), do: :escalated

  def gated_call(job_id, tool, params) do
    case Crane.ToolRunner.call(job_id, tool, params) do
      {:error, :schema, message} = err ->
        case gate_denial(job_id, tool, params) do
          nil -> err
          reason -> {:denied, reason, message}
        end

      other ->
        other
    end
  end

  defp gate_denial(job_id, tool, params) do
    case Crane.Mandate.Gate.decide_for_job(job_id, tool, params, record: false) do
      {:deny, reason, _} ->
        reason

      _ ->
        case Crane.Delegation.Authority.depth_denial_for_job(job_id, tool, params) do
          nil -> nil
          _ -> :delegation_depth
        end
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @not_fetched_chars 200

  @doc false
  def envelope(key, ok, missed \\ []) do
    head =
      case ok do
        [] ->
          "THIS ROUTINE'S USUAL CALLS (#{key}) were tried by the runtime before your first step; none answered.\n"

        _ ->
          "CALLS THIS ROUTINE MAKES EVERY TIME (#{key}), made by the runtime before your first step. " <>
            "Their results are below; you do not need to make these calls again.\n" <>
            Enum.map_join(Enum.with_index(ok, 1), "\n", fn {{c, {text, _}}, i} ->
              "\n#{i}. #{c.tool}(#{render_params(c.params)})\n#{text}"
            end)
      end

    body =
      case missed do
        [] -> head
        _ -> head <> if(ok == [], do: "", else: "\n\n") <> not_fetched(missed)
      end

    Envelope.new(@seam, body,
      retrieval: :handoff,
      source: "calls this routine makes every time, made for you by the runtime",
      about: :this_job
    )
  end

  defp not_fetched(missed) do
    "NOT FETCHED (make the call yourself if you need it):\n" <>
      Enum.map_join(missed, "\n", fn {c, reason} ->
        "- #{c.tool}(#{render_params(c.params)}) — #{clip_error(reason)}"
      end)
  end

  @doc false
  def clip_error(text) do
    case String.length(text) do
      n when n <= @not_fetched_chars ->
        text

      n ->
        String.slice(text, 0, @not_fetched_chars) <>
          " […#{n - @not_fetched_chars} more chars cut]"
    end
  end

  @spec render_value(term(), pos_integer()) :: {String.t(), boolean()}
  def render_value(value, max) do
    text =
      cond do
        is_binary(value) -> value
        true -> inspect(value, limit: :infinity, printable_limit: :infinity, pretty: true)
      end

    case String.length(text) do
      n when n <= max ->
        {text, false}

      n ->
        {String.slice(text, 0, max) <>
           "\n[… clipped, #{n - max} more chars; call the tool yourself for the rest]", true}
    end
  end

  defp render_params(params) do
    params
    |> Enum.sort()
    |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{if is_binary(v), do: v, else: inspect(v)}" end)
  end

  defp failure({:denied, reason, message}),
    do: "denied by the gate (#{inspect(reason)}): #{message |> to_text() |> String.slice(0, 300)}"

  defp failure({:error, class, reason}),
    do: "#{class}: #{reason |> to_text() |> String.slice(0, 300)}"

  defp failure({:error, reason}), do: reason |> to_text() |> String.slice(0, 300)
  defp failure(other), do: other |> inspect() |> String.slice(0, 300)

  defp to_text(r) when is_binary(r), do: r
  defp to_text(r), do: inspect(r)

  defp field(payload, k) when is_map(payload),
    do: Map.get(payload, k) || Map.get(payload, Atom.to_string(k))

  defp field(_, _), do: nil

  defp safe_scope(job_id) do
    Crane.Context.Provenance.scope(job_id)
  rescue
    e ->
      Crane.FailSoft.record("routine_prefetch.scope", e)
      nil
  catch
    kind, reason ->
      Crane.FailSoft.record("routine_prefetch.scope", {kind, reason})
      nil
  end
end
