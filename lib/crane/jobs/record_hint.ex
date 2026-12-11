# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RecordHint do
  @moduledoc """
  Builds the mechanical RECORD OF THIS JOB hint for a job's reasoning loop, from its turns and
  the options passed in. The hint lists succeeded tool effects, failed calls, already-answered
  reads, outstanding obligations, work done by other jobs on the same request, pending sub-job
  questions, parked waits and unresolved needs. Every part is derived from tool results.
  Internal errors are recorded and yield empty results rather than raising.
  - build/2 returns the line with its component lists; line/2 returns only the line, or nil.
  - tries/1 summarizes failed tool calls.
  - answered/2 lists read-only calls already made.
  - confirmed_available/1 and denied_but_available/2 list tools found but not yet called.
  """

  alias Crane.Jobs.ReportCheck

  @max_failures 3
  @answered_prefix "already answered in this job (the same call again returns what you already have): "
  @answered_prefix_trimmed "already answered in this job (the same call returns the same result; " <>
                             "one the history above does not show in full is out of view, not lost): "
  @max_answered 8
  @answered_value_chars 48
  @unstaffed_re ~r/status:\s*"?(?:shadow|spawning|offline|retired)"?|"status"\s*=>\s*"(?:shadow|spawning|offline|retired)"/i

  @spec line([map()], keyword()) :: String.t() | nil
  def line(turns, opts \\ []), do: build(turns, opts).line

  @spec build([map()], keyword()) :: %{
          line: String.t() | nil,
          succeeded: [String.t()],
          failed: [String.t()],
          available: [String.t()],
          confirmed: [String.t()],
          answered: [String.t()]
        }
  def build(turns, opts \\ [])

  def build(turns, opts) when is_list(turns) do
    succeeded = ReportCheck.effects(turns)
    answered = answered(turns, opts)
    failed = failures(turns)
    available = denied_but_available(turns, opts)
    confirmed = confirmed_available(turns)
    lineage = lineage_lines(Keyword.get(opts, :lineage, []))
    outstanding = outstanding_lines(Keyword.get(opts, :obligations, []))

    count =
      count_line(
        Keyword.get(opts, :requested),
        Keyword.get(opts, :started),
        Keyword.get(opts, :requested_items, [])
      )

    questions = sub_job_questions(turns)
    parked = parked_wait_lines(turns)
    answer = requester_answer_line(turns)
    needs = need_lines(turns)

    parts =
      [
        succeeded != [] && succeeded_prefix(turns, succeeded) <> Enum.join(succeeded, "; "),
        answered != [] && @answered_prefix <> Enum.join(answered, "; "),
        lineage != [] &&
          "already done by another job working on this same request (do not repeat): " <>
            Enum.join(lineage, "; "),
        outstanding != [] &&
          "still outstanding in this request (not finished, or finished and not delivered — poll or deliver it, or end partial naming it): " <>
            Enum.join(outstanding, "; "),
        count,
        questions != [] &&
          "a sub-job of yours ended NEEDING something from you (answer it by delegating again with the answer in the goal, or carry it to your own requester; never guess it): " <>
            Enum.join(questions, "; "),
        parked != [] &&
          "a sub-job of yours is PARKED holding its work until you answer (" <>
            Enum.join(parked, "; ") <>
            ") — answer from what you know or carry its question to your own requester; " <>
            "call delegate now with that resume_job_id and the answer as the goal; never guess the answer",
        answer,
        needs != [] && "UNRESOLVED NEED — " <> Enum.join(needs, "; "),
        failed != [] && "failed: " <> Enum.join(failed, "; "),
        confirmed != [] &&
          "confirmed callable here by your own find_capability and not yet called: " <>
            Enum.join(confirmed, ", "),
        available != [] &&
          "denied somewhere in your context but available to this job and not yet called: " <>
            Enum.join(available, ", ")
      ]
      |> Enum.filter(&is_binary/1)

    line =
      case parts do
        [] ->
          nil

        parts ->
          "RECORD OF THIS JOB (mechanical, from tool results — trust it over any earlier wording): " <>
            Enum.join(parts, ". ") <> "."
      end

    %{
      line: line,
      succeeded: succeeded,
      failed: failed,
      available: available,
      confirmed: confirmed,
      answered: answered
    }
  rescue
    _ -> %{line: nil, succeeded: [], failed: [], available: [], confirmed: [], answered: []}
  end

  def build(_, _),
    do: %{line: nil, succeeded: [], failed: [], available: [], confirmed: [], answered: []}

  @spec on_trimmed_history(String.t() | nil) :: String.t() | nil
  def on_trimmed_history(text) when is_binary(text),
    do: String.replace(text, @answered_prefix, @answered_prefix_trimmed, global: false)

  def on_trimmed_history(other), do: other

  @spec confirmed_available([map()]) :: [String.t()]
  def confirmed_available(turns) when is_list(turns) do
    called =
      turns |> Enum.filter(&(&1.role == "tool_call")) |> Enum.map(&tool_of/1) |> MapSet.new()

    turns
    |> Enum.filter(&(&1.role == "observation" and tool_of(&1) == "find_capability"))
    |> Enum.flat_map(fn t ->
      case t.content do
        %{ok: true, value: %{tool: tool, tool_available: true}} when is_binary(tool) ->
          [tool]

        %{ok: true, value: %{"tool" => tool, "tool_available" => true}} when is_binary(tool) ->
          [tool]

        _ ->
          []
      end
    end)
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(called, &1))
  rescue
    e ->
      Crane.FailSoft.record("record_hint.confirmed_available", e)
      []
  end

  def confirmed_available(_), do: []

  @spec denied_but_available([map()], keyword()) :: [String.t()]
  def denied_but_available(turns, opts \\ []) when is_list(turns) do
    admitted? = Keyword.get(opts, :admitted?)

    if is_function(admitted?, 1) do
      called =
        turns |> Enum.filter(&(&1.role == "tool_call")) |> Enum.map(&tool_of/1) |> MapSet.new()

      [Keyword.get(opts, :goal) | Enum.map(turns, &context_of/1)]
      |> Enum.filter(&is_binary/1)
      |> Enum.flat_map(&ReportCheck.denied_subjects/1)
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(called, &1))
      |> Enum.reject(&ReportCheck.reported_unavailable?(&1, turns))
      |> Enum.reject(&own_live_negative?(&1, turns))
      |> Enum.filter(&safe_admitted?(admitted?, &1))
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("record_hint.denied_but_available", e)
      []
  end

  def denied_but_available(_, _), do: []

  @spec answered([map()], keyword()) :: [String.t()]
  def answered(turns, opts \\ [])

  def answered(turns, opts) when is_list(turns) do
    case Keyword.get(opts, :read?) do
      read? when is_function(read?, 1) or is_function(read?, 2) ->
        effect_tools = ReportCheck.effect_tools()

        turns
        |> answered_calls()
        |> Enum.filter(fn c ->
          c.tool not in ["done" | effect_tools] and read_call?(read?, c.tool, c.params)
        end)
        |> Enum.group_by(& &1.line)
        |> Enum.map(fn {line, calls} ->
          last = calls |> Enum.map(& &1.index) |> Enum.max()
          results = calls |> Enum.map(& &1.result) |> Enum.uniq()

          text =
            case {length(calls), results} do
              {1, _} -> line
              {n, [_]} -> "#{line} (asked #{n} times, same answer each time)"
              {n, _} -> "#{line} (asked #{n} times)"
            end

          {last, text}
        end)
        |> Enum.sort()
        |> Enum.map(&elem(&1, 1))
        |> Enum.take(-@max_answered)

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("record_hint.answered", e)
      []
  end

  def answered(_, _), do: []

  defp answered_calls(turns) do
    {found, _} =
      turns
      |> Enum.with_index()
      |> Enum.reduce({[], nil}, fn {t, i}, {acc, call} ->
        cond do
          t.role == "tool_call" ->
            {acc, t}

          t.role == "observation" and ok_observation?(t) and is_map(call) ->
            case call_of(call) do
              {tool, params} ->
                if tool == tool_of(t) do
                  {[
                     %{
                       tool: tool,
                       params: params,
                       line: call_line(tool, params),
                       result: result_of(t.content),
                       index: i
                     }
                     | acc
                   ], nil}
                else
                  {acc, nil}
                end

              nil ->
                {acc, nil}
            end

          true ->
            {acc, call}
        end
      end)

    Enum.reverse(found)
  end

  defp ok_observation?(%{content: %{ok: true}} = t), do: is_nil(failure_class(t))
  defp ok_observation?(%{content: %{"ok" => true}} = t), do: is_nil(failure_class(t))
  defp ok_observation?(_), do: false

  defp result_of(%{value: v}), do: v
  defp result_of(%{"value" => v}), do: v
  defp result_of(other), do: other

  defp call_of(%{content: c}) when is_binary(c) do
    case Jason.decode(c) do
      {:ok, %{"tool" => tool} = m} when is_binary(tool) -> {tool, params_of(m["params"])}
      _ -> nil
    end
  end

  defp call_of(%{content: %{} = c}) do
    case c[:tool] || c["tool"] do
      tool when is_binary(tool) -> {tool, params_of(c[:params] || c["params"])}
      _ -> nil
    end
  end

  defp call_of(_), do: nil

  defp params_of(%{} = p), do: Map.new(p, fn {k, v} -> {to_string(k), v} end)
  defp params_of(_), do: %{}

  defp call_line(tool, params) when map_size(params) == 0, do: tool

  defp call_line(tool, params) do
    shown =
      params
      |> Enum.sort()
      |> Enum.map_join(" ", fn {k, v} ->
        v =
          if is_binary(v) or is_number(v) or is_boolean(v),
            do: to_string(v),
            else: Jason.encode!(v)

        v = String.replace(v, ~r/\s+/, " ")

        v =
          if String.length(v) > @answered_value_chars,
            do: String.slice(v, 0, @answered_value_chars - 1) <> "…",
            else: v

        "#{k}=#{v}"
      end)

    "#{tool} #{shown}"
  end

  @spec own_live_negative?(String.t(), [map()]) :: boolean()
  def own_live_negative?("delegate", turns) when is_list(turns) do
    Enum.any?(turns, fn t ->
      t.role == "observation" and tool_of(t) == "find_capability" and
        Regex.match?(@unstaffed_re, inspect(Map.get(t, :content)))
    end)
  rescue
    _ -> false
  end

  def own_live_negative?(_, _), do: false

  defp outstanding_lines(entries) when is_list(entries) do
    entries |> Crane.Jobs.Obligations.render_outstanding() |> Enum.take(-@max_failures)
  rescue
    e ->
      Crane.FailSoft.record("record_hint.outstanding_lines", e)
      []
  end

  defp outstanding_lines(_), do: []

  defp count_line(requested, started, items)
       when is_integer(requested) and is_integer(started) and requested > 1 and
              started < requested do
    named =
      case items do
        [_ | _] ->
          " (" <>
            (items
             |> Enum.with_index(1)
             |> Enum.map_join("; ", fn {it, i} -> "#{i}: #{String.slice(it, 0, 80)}" end)) <> ")"

        _ ->
          ""
      end

    "the request asks for #{requested} outputs#{named} and this request has started #{started}"
  end

  defp count_line(_, _, _), do: false

  defp lineage_lines(entries) when is_list(entries) do
    entries
    |> Enum.map(fn e ->
      identity = Map.get(e, :identity) || %{}

      ident =
        identity
        |> Enum.sort()
        |> Enum.map_join(", ", fn {k, v} -> "#{k}=#{v |> to_string() |> String.slice(0, 80)}" end)

      by = if Map.get(e, :job_id), do: " by #{e.job_id}", else: ""
      "#{Map.get(e, :tool)} ok" <> if(ident != "", do: " #{ident}", else: "") <> by
    end)
    |> Enum.take(-@max_failures)
  rescue
    e ->
      Crane.FailSoft.record("record_hint.lineage_lines", e)
      []
  end

  defp lineage_lines(_), do: []
  defp context_of(%{role: "plan", meta: %{tool_name: "planning"}}), do: nil
  defp context_of(%{role: "plan", meta: %{"tool_name" => "planning"}}), do: nil
  defp context_of(%{role: "plan", content: c}) when is_binary(c), do: c

  defp context_of(%{role: "tool_call", content: c}) when is_binary(c) do
    case Jason.decode(c) do
      {:ok, %{"thought" => t}} when is_binary(t) -> t
      _ -> nil
    end
  end

  defp context_of(%{role: "tool_call", content: %{thought: t}}) when is_binary(t), do: t
  defp context_of(%{role: "tool_call", content: %{"thought" => t}}) when is_binary(t), do: t
  defp context_of(_), do: nil

  defp failures(turns) do
    groups =
      turns
      |> Enum.with_index()
      |> Enum.filter(fn {t, _} ->
        Map.get(t, :role) == "observation" and tool_of(t) not in [nil, "done"]
      end)
      |> Enum.group_by(fn {t, _} -> tool_of(t) end)

    failing =
      groups
      |> Enum.flat_map(fn {tool, list} ->
        case Enum.filter(list, fn {t, _} -> failed?(t.content) end) do
          [] ->
            []

          fails ->
            {_, last_i} = List.last(fails)
            later_ok = Enum.find(list, fn {t, i} -> i > last_i and ok_observation?(t) end)
            [{tool, Enum.map(fails, &elem(&1, 0)), later_ok && elem(later_ok, 0), last_i}]
        end
      end)
      |> Enum.sort_by(&elem(&1, 3))

    shown = Enum.take(failing, -@max_failures)
    cut = Enum.drop(failing, -@max_failures)

    lines = Enum.map(shown, &try_line/1)

    case cut do
      [] ->
        lines

      cut ->
        n = cut |> Enum.map(&length(elem(&1, 1))) |> Enum.sum()
        k = length(cut)

        lines ++
          [
            "and #{n} more failed #{plural(n, "call", "calls")} of #{k} other #{plural(k, "tool", "tools")}, not listed here"
          ]
    end
  end

  @spec tries([map()] | term()) :: [String.t()]
  def tries(turns) when is_list(turns) do
    failures(turns)
  rescue
    e ->
      Crane.FailSoft.record("record_hint.tries", e)
      []
  end

  def tries(_), do: []

  defp try_line({tool, fails, later_ok, _}) do
    n = length(fails)

    classes =
      fails
      |> Enum.map(&failure_class/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&to_string/1)
      |> Enum.uniq()

    errors = Enum.map(fails, &error_key/1)
    same? = n >= 2 and hd(errors) != nil and Enum.all?(errors, &(&1 == hd(errors)))

    steps = fails |> Enum.map(&step_of/1) |> Enum.reject(&is_nil/1)
    first_at = stamp(hd(fails))
    last_at = stamp(List.last(fails))

    where =
      cond do
        n == 1 ->
          [steps != [] && "step #{hd(steps)}", last_at] |> Enum.filter(&is_binary/1)

        true ->
          [
            steps != [] && "steps " <> step_span(steps),
            first_at && "first " <> first_at,
            last_at && "last " <> last_at
          ]
          |> Enum.filter(&is_binary/1)
      end

    "#{tool} failed" <>
      if(n > 1, do: " #{n} times", else: "") <>
      if(same?, do: ", same error each time", else: "") <>
      if(classes != [], do: " [#{Enum.join(classes, "/")}]", else: "") <>
      if(where != [], do: " (" <> Enum.join(where, ", ") <> ")", else: "") <>
      case later_ok do
        nil ->
          ""

        t ->
          ", then a later #{tool} call returned ok" <>
            if(step_of(t), do: " (step #{step_of(t)})", else: "")
      end
  end

  defp succeeded_prefix(turns, succeeded) do
    tools = MapSet.new(succeeded, fn l -> l |> String.split(" ", parts: 2) |> hd() end)

    latest =
      turns
      |> Enum.filter(fn t ->
        Map.get(t, :role) == "observation" and MapSet.member?(tools, tool_of(t)) and
          ok_observation?(t)
      end)
      |> List.last()

    case latest && stamp(latest) do
      at when is_binary(at) -> "succeeded (latest #{at}): "
      _ -> "succeeded: "
    end
  end

  defp step_span(steps) when length(steps) <= 4, do: Enum.join(steps, ", ")
  defp step_span(steps), do: "#{hd(steps)}…#{List.last(steps)}"

  defp plural(1, one, _), do: one
  defp plural(_, _, many), do: many

  defp error_key(%{content: c}) when is_map(c) do
    case Map.get(c, :error) || Map.get(c, "error") do
      nil -> nil
      e when is_binary(e) -> String.slice(e, 0, 160)
      e -> e |> inspect() |> String.slice(0, 160)
    end
  end

  defp error_key(_), do: nil
  defp stamp(%{at: at}), do: stamp_value(at)
  defp stamp(%{"at" => at}), do: stamp_value(at)
  defp stamp(_), do: nil

  defp stamp_value(%DateTime{} = d), do: d |> DateTime.truncate(:second) |> DateTime.to_iso8601()

  defp stamp_value(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, d, _} -> stamp_value(d)
      _ -> nil
    end
  end

  defp stamp_value(_), do: nil

  defp failed?(%{ok: false}), do: true
  defp failed?(%{"ok" => false}), do: true
  defp failed?(_), do: false

  defp failure_class(%{content: %{failure_class: fc}}) when not is_nil(fc), do: fc
  defp failure_class(%{content: %{"failure_class" => fc}}) when not is_nil(fc), do: fc
  defp failure_class(%{meta: %{failure_class: fc}}) when not is_nil(fc), do: fc
  defp failure_class(_), do: nil

  defp tool_of(%{meta: meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(_), do: nil

  defp step_of(%{meta: meta}) when is_map(meta), do: Map.get(meta, :step)
  defp step_of(_), do: nil

  defp read_call?(fun, tool, params) when is_function(fun, 2) do
    fun.(tool, params) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp read_call?(fun, tool, _params), do: safe_admitted?(fun, tool)

  defp safe_admitted?(fun, tool) do
    fun.(tool) == true
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc false
  @spec sub_job_questions([map()]) :: [String.t()]
  def sub_job_questions(turns) when is_list(turns) do
    indexed = Enum.with_index(turns)

    last_delegate_call =
      indexed
      |> Enum.filter(fn {t, _} -> t.role == "tool_call" and tool_of(t) == "delegate" end)
      |> Enum.map(fn {_, i} -> i end)
      |> List.last()

    indexed
    |> Enum.filter(fn {t, i} ->
      t.role == "observation" and tool_of(t) == "delegate" and
        (last_delegate_call == nil or i > last_delegate_call) and question_of(t) != nil and
        not parked_obs?(t)
    end)
    |> Enum.map(fn {t, _} ->
      q = question_of(t)

      case sub_job_of(t) do
        nil -> "asked: \"#{q}\""
        sub -> "#{sub} asked: \"#{q}\""
      end
    end)
    |> Enum.take(-3)
  end

  def sub_job_questions(_), do: []
  @doc false
  @spec parked_wait_lines([map()]) :: [String.t()]
  def parked_wait_lines(turns) when is_list(turns) do
    indexed = Enum.with_index(turns)

    last_delegate_call =
      indexed
      |> Enum.filter(fn {t, _} -> t.role == "tool_call" and tool_of(t) == "delegate" end)
      |> Enum.map(fn {_, i} -> i end)
      |> List.last()

    indexed
    |> Enum.filter(fn {t, i} ->
      t.role == "observation" and tool_of(t) == "delegate" and
        (last_delegate_call == nil or i > last_delegate_call) and question_of(t) != nil and
        parked_obs?(t)
    end)
    |> Enum.map(fn {t, _} ->
      q = question_of(t)

      case sub_job_of(t) do
        nil -> "a parked sub-job needs: \"#{q}\""
        sub -> "resume_job_id \"#{sub}\" needs: \"#{q}\""
      end
    end)
    |> Enum.take(-3)
  end

  def parked_wait_lines(_), do: []
  @doc false
  @spec requester_answer_line([map()]) :: String.t() | nil
  def requester_answer_line(turns) when is_list(turns) do
    turns
    |> Enum.filter(fn t -> t.role == "observation" and tool_of(t) == "resume" end)
    |> List.last()
    |> case do
      %{content: %{ok: true, value: %{requester_answer: a}}} when is_binary(a) and a != "" ->
        "your requester ANSWERED the question you parked on: \"#{String.slice(a, 0, 300)}\" — " <>
          "continue from your prior work with it; do not re-ask it"

      _ ->
        nil
    end
  rescue
    _ -> nil
  end

  def requester_answer_line(_), do: nil

  defp parked_obs?(%{content: %{ok: true, value: %{needs_input: true}}}), do: true
  defp parked_obs?(_), do: false

  defp question_of(%{content: %{ok: true, value: %{question: q}}}) when is_binary(q) and q != "",
    do: q

  defp question_of(_), do: nil

  defp sub_job_of(%{content: %{value: %{sub_job_id: id}}}) when is_binary(id), do: id
  defp sub_job_of(_), do: nil
  @doc false
  @spec need_lines([map()]) :: [String.t()]
  def need_lines(turns) when is_list(turns) do
    indexed = Enum.with_index(turns)

    last_action =
      indexed
      |> Enum.filter(fn {t, _} -> t.role == "tool_call" and tool_of(t) in ["delegate", "done"] end)
      |> Enum.map(fn {_, i} -> i end)
      |> List.last()

    indexed
    |> Enum.filter(fn {t, i} ->
      t.role == "observation" and (last_action == nil or i > last_action) and need_of(t) != nil
    end)
    |> List.last()
    |> case do
      nil -> []
      {t, _} -> [need_of(t)]
    end
  end

  def need_lines(_), do: []

  defp need_of(%{content: %{ok: true, value: %{unresolved_need: %{what_next: s}}}})
       when is_binary(s) and s != "",
       do: s

  defp need_of(%{content: %{ok: true, value: %{in_flight_sibling: %{what_next: s}}}})
       when is_binary(s) and s != "",
       do: s

  defp need_of(_), do: nil
end
