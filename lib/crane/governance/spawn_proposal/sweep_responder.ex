# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.SpawnProposal.SweepResponder do
  @moduledoc """
  Answers inquiries about a spawn need that is on file, using only what it can read: the gap
  record for that need, the goals and tool names of jobs that hit it, and appended context
  from capability requests. Each field is returned either as a grounded value with a basis
  note or as an unknown with the reason the record cannot supply it. The module declines when
  the inquiry names no need or the need has no record. Field names are classified by exact
  name or by words in the name and question.
  - answer/2 builds the field map and evidence for an inquiry, with injectable lookups in opts
  - evidence/2 collects goals, contexts, tool names and job ids for a gap record
  - classify/1 maps a field to the kind of evidence that answers it
  - answerable/0 lists the field names recognized
  - identity/0 returns the responder identity string
  """

  @behaviour Crane.Inquiry.Responder

  alias Crane.{ContextBuffer, EventLog, Inquiry}
  alias Crane.Needs.{GapName, SpawnPolicy}

  @identity "system:spawn-sweep"
  @max_quotes 5

  def identity, do: @identity

  @impl true
  def answer(%Inquiry{} = q), do: answer(q, [])

  @spec answer(Inquiry.t(), keyword()) :: {:ok, map(), map()} | {:decline, String.t()}
  def answer(%Inquiry{ref: ref, fields: fields}, opts) do
    need = ref |> need_of() |> to_string() |> String.trim()
    on_file_fn = Keyword.get(opts, :on_file_fn, &SpawnPolicy.on_file/1)
    rec = if need == "", do: nil, else: on_file_fn.(need)

    cond do
      need == "" ->
        {:decline,
         "the inquiry does not say which need it is about (ref.need); the sweep answers for a need on its record"}

      is_nil(rec) ->
        {:decline,
         "nothing is on file for '#{need}' under any related name; the sweep has no record to answer from"}

      true ->
        ev = evidence(rec, opts)
        {:ok, Map.new(fields, fn f -> {f.name, field(classify(f), f, ev)} end), ev}
    end
  end

  @spec evidence(map(), keyword()) :: map()
  def evidence(rec, opts \\ []) do
    goal_fn = Keyword.get(opts, :goal_fn, &goal_of/1)
    contexts_fn = Keyword.get(opts, :contexts_fn, &contexts_for/1)
    tools_fn = Keyword.get(opts, :tools_fn, &tools_called/1)
    job_ids = rec |> Map.get(:job_ids, []) |> Enum.filter(&is_binary/1)

    goals =
      for id <- job_ids,
          g = goal_fn.(id),
          is_binary(g) and String.trim(g) != "",
          do: %{job: id, goal: String.slice(String.trim(g), 0, 400)}

    %{
      need: rec.need,
      spellings: Map.get(rec, :spellings, [rec.need]),
      jobs: Map.get(rec, :jobs, length(job_ids)),
      job_ids: job_ids,
      window_h: Map.get(rec, :window_h),
      first_seen: Map.get(rec, :first_seen),
      last_seen: Map.get(rec, :last_seen),
      goals: Enum.take(goals, @max_quotes),
      contexts: rec.need |> contexts_fn.() |> Enum.take(@max_quotes),
      tools:
        job_ids
        |> Enum.flat_map(tools_fn)
        |> Enum.frequencies()
        |> Enum.sort_by(fn {t, n} -> {-n, t} end)
        |> Enum.map(&elem(&1, 0))
    }
  end

  @names %{
    "need" => :need,
    "capability" => :need,
    "spellings" => :spellings,
    "also_filed_as" => :spellings,
    "names" => :spellings,
    "purpose" => :purpose,
    "why" => :purpose,
    "why_needed" => :purpose,
    "example_tasks" => :examples,
    "examples" => :examples,
    "real_requests" => :examples,
    "requests" => :examples,
    "how_to_work" => :how,
    "how" => :how,
    "method" => :how,
    "steps" => :how,
    "tools" => :tools,
    "neighborhood" => :tools,
    "tools_needed" => :tools,
    "acceptance_goal" => :acceptance,
    "acceptance_test" => :acceptance,
    "test" => :acceptance,
    "acceptance_expect" => :expect,
    "boundaries" => :boundaries,
    "must_not" => :boundaries,
    "how_often" => :frequency,
    "frequency" => :frequency,
    "recurrence" => :frequency
  }

  def answerable,
    do: for({name, kind} <- @names, kind not in [:expect, :boundaries], do: name) |> Enum.sort()

  @words [
    {:boundaries,
     ~w(boundary boundaries must_not forbidden limit limits constraint constraints prohibited never)},
    {:expect,
     ~w(expect expected criteria criterion verification verify passing output_format format)},
    {:acceptance, ~w(acceptance test)},
    {:tools, ~w(tool tools neighborhood neighbourhood)},
    {:how, ~w(how method steps procedure workflow approach)},
    {:examples, ~w(example examples request requests task tasks real asked input)},
    {:frequency, ~w(often frequency recurrence recur many times)},
    {:spellings, ~w(spelling spellings names called filed)},
    {:purpose, ~w(purpose why for_whom)}
  ]

  @spec classify(map()) :: atom()
  def classify(%{name: name} = f) do
    case Map.get(@names, name) do
      nil ->
        name_words = name |> String.downcase() |> String.split(~r/[^a-z]+/, trim: true)

        question_words =
          f
          |> Map.get(:question, "")
          |> String.downcase()
          |> String.split(~r/[^a-z]+/, trim: true)

        by = fn words ->
          Enum.find_value(@words, fn {kind, ws} -> Enum.any?(words, &(&1 in ws)) && kind end)
        end

        by.(name_words) || by.(question_words) || :other

      kind ->
        kind
    end
  end

  defp field(:need, f, ev),
    do: grounded(f, ev.need, "the gap record's canonical name (#{GapName.key(ev.need)})")

  defp field(:spellings, f, ev),
    do: grounded(f, ev.spellings, "every name the need was filed under, #{basis_jobs(ev)}")

  defp field(:frequency, %{type: "number"}, ev),
    do: %{
      "value" => ev.jobs,
      "basis" => "distinct jobs in the last #{ev.window_h} h, #{basis_jobs(ev)}",
      "grounded" => true
    }

  defp field(:frequency, f, ev),
    do:
      grounded(
        f,
        "#{ev.jobs} distinct job(s) in the last #{ev.window_h} h, first #{ev.first_seen || "?"}, last #{ev.last_seen || "?"}",
        basis_jobs(ev)
      )

  defp field(:purpose, f, ev) do
    grounded(
      f,
      "Supplies '#{ev.need}': #{ev.jobs} distinct job(s) in the last #{ev.window_h} h looked for it and no actor or tool " <>
        "provided it (filed as: #{Enum.join(Enum.take(ev.spellings, 5), ", ")}).",
      "a count from the gap record, #{basis_jobs(ev)} — it says THAT the need recurs, not what the actor should be"
    )
  end

  defp field(:examples, f, %{goals: [_ | _] = goals}),
    do:
      grounded(
        f,
        Enum.map(goals, & &1.goal),
        "the registered goals of the jobs that hit the gap, as written: " <>
          Enum.map_join(goals, ", ", & &1.job)
      )

  defp field(:examples, _f, ev),
    do:
      unknown(
        "the jobs that hit the gap (#{Enum.join(ev.job_ids, ", ")}) are no longer in the context buffer; their goals are in the event store (job_record)"
      )

  defp field(:acceptance, f, %{goals: [first | _]}),
    do:
      grounded(
        f,
        first.goal,
        "the goal of #{first.job}, a real request that hit the gap — a candidate test, not a chosen one"
      )

  defp field(:acceptance, _f, _ev),
    do: unknown("no goal of a job that hit the gap could be read; a test needs one real request")

  defp field(:how, f, %{contexts: [_ | _] = contexts}),
    do:
      grounded(
        f,
        Enum.map_join(contexts, " | ", & &1.context),
        "what actors wrote when they filed the need: " <>
          Enum.map_join(contexts, ", ", &(&1.actor || &1.job || "?"))
      )

  defp field(:how, _f, _ev),
    do:
      unknown(
        "the record holds what was asked for, never how to do it: no job that hit the gap did the work, and nobody appended context when filing"
      )

  defp field(:tools, f, %{tools: [_ | _] = tools}),
    do:
      grounded(
        f,
        Enum.take(tools, 8),
        "tools the jobs that hit the gap called (what they reached for, not what the work needs)"
      )

  defp field(:tools, _f, _ev),
    do:
      unknown(
        "the jobs that hit the gap are no longer in the context buffer, so what they called is not readable here"
      )

  defp field(:expect, _f, _ev),
    do: unknown("the record holds requests, not what a passing answer contains")

  defp field(:boundaries, _f, _ev),
    do: unknown("nothing on record says what the actor must not do")

  defp field(:other, f, _ev),
    do:
      unknown(
        "the sweep holds only the gap record (names, jobs, their goals, appended context); '#{f.name}' is not something it records"
      )

  defp grounded(%{type: "list"}, value, basis),
    do: %{"value" => List.wrap(value), "basis" => basis, "grounded" => true}

  defp grounded(%{type: "text"}, value, basis) when is_list(value),
    do: %{"value" => Enum.join(value, " | "), "basis" => basis, "grounded" => true}

  defp grounded(%{type: "text"}, value, basis),
    do: %{"value" => value, "basis" => basis, "grounded" => true}

  defp grounded(%{type: type}, value, basis),
    do:
      unknown(
        "the record holds #{inspect(value, limit: 6, printable_limit: 200)} (#{basis}); it cannot be read as a #{type}"
      )

  defp unknown(note), do: %{"unknown" => true, "note" => note}

  defp basis_jobs(%{job_ids: []}), do: "no job ids on the record"
  defp basis_jobs(%{job_ids: ids}), do: "jobs " <> Enum.join(Enum.take(ids, 6), ", ")

  defp need_of(%{"need" => need}), do: need
  defp need_of(%{need: need}), do: need
  defp need_of(_), do: nil

  defp goal_of(job_id) do
    case ContextBuffer.get_job_meta(job_id) do
      %{goal: g} when is_binary(g) -> g
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp contexts_for(need) do
    SpawnPolicy.capability_stream()
    |> EventLog.recent(200)
    |> Enum.filter(&(&1.type == "capability_request"))
    |> Enum.map(fn %{payload: p} -> Map.new(p, fn {k, v} -> {to_string(k), v} end) end)
    |> Enum.filter(fn p ->
      ctx = p["context"] |> to_string() |> String.trim()
      ctx != "" and GapName.related?(to_string(p["capability"]), need)
    end)
    |> Enum.map(
      &%{
        context: String.slice(String.trim(&1["context"]), 0, 400),
        actor: &1["actor_id"],
        job: &1["job_id"]
      }
    )
  rescue
    e ->
      Crane.FailSoft.record("sweep_responder.contexts_for", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("sweep_responder.contexts_for", {:exit, reason})
      []
  end

  defp tools_called(job_id) do
    job_id
    |> ContextBuffer.get()
    |> Enum.filter(&(&1.role == "observation"))
    |> Enum.map(&Map.get(&1.meta, :tool_name))
    |> Enum.filter(&(is_binary(&1) and &1 not in ["done", "find_capability"]))
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("sweep_responder.tools_called", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("sweep_responder.tools_called", {:exit, reason})
      []
  end
end
