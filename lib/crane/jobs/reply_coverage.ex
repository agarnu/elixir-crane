# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ReplyCoverage do
  @moduledoc """
  Checks whether a reply responded to each thing the sender's message expected a response to.
  It splits the message into numbered units, has a reading grade each unit against the reply
  with one of five statuses, and requires every quoted span to appear verbatim in the reply.
  The job's own tool record can reclassify a reply's decline or silence, and the result is
  appended to the job's event log. Units left unanswered can also be written into the
  conversation history as a system note. Observation runs after the reply, in the background
  unless configured otherwise, and is skipped for channels not listed in configuration.
  - after_reply/5 schedules observation of a reply to a message
  - units_for/3 extracts the expected response units from a message
  - grade/3 assigns a status to each unit from the reading
  - summary/1 counts statuses and computes the answered ratio
  - enabled?/0 and channels/0 read the on/off switch and the channel list
  """

  @behaviour Crane.Jobs.Reading

  alias Crane.Jobs.{AskReading, Reading, ReportCheck, TeachingReading}

  @max_tokens 900
  @temperature 0.0
  @timeout_ms 30_000
  @max_chars 4_000
  @default_channels ["telegram_operator", "engineer", "operator"]
  @default_teaching_wait_ms 90_000
  @teaching_poll_ms 2_000

  @statuses ~w(answered declined deferred distorted dropped)
  @join_statuses ~w(withheld)
  @dependent_kinds ~w(request question decision)
  @unmet_statuses ~w(dropped distorted deferred withheld)
  @teaching_ask "take this point up as it was stated"

  @type unit :: %{kind: String.t(), quote: String.t(), ask: String.t(), from: String.t()}
  @type graded :: %{
          optional(:via) => String.t(),
          n: pos_integer(),
          kind: String.t(),
          from: String.t(),
          status: String.t(),
          said: String.t() | nil,
          quoted: boolean()
        }

  @system_prompt """
  You check whether an AI assistant's reply responded to each thing an operator's message expected a response to. You are given the MESSAGE, the numbered UNITS found in it (each with the operator's exact words), and the REPLY. Judge the reply's TEXT only: you cannot see whether the assistant really did anything.

  Answer with a single JSON object and nothing else:
  {"units": [{"n": 1, "reply_quote": "<the exact words of the REPLY that respond to this unit, or an empty string>", "status": "answered" | "declined" | "deferred" | "distorted" | "dropped"}]}

  For each unit, first copy the words of the REPLY that respond to it, then choose a status. The quote must come from the text under REPLY, exactly and contiguously: never from the MESSAGE, never from the UNITS list. Use "" only when no words of the reply respond to the unit.
  - "answered": the reply answers the question; or gives the request's result (the answer, the file path, the thing asked for) or says it was done, even without describing the steps; or keeps the offered alternatives open, or chooses one and says why; or takes up the decision or the taught point as it was stated. A reply that only explains how it could be done has not answered a request.
  - "declined": the reply says that it cannot or will not do this, or that it stopped. Quote those words.
  - "deferred": the reply only promises it for later ("I will ...", "I'll make sure ...") without answering it or reporting it done.
  - "distorted": the reply responds to something different from what the message said: it answers another question, treats one offered alternative as already decided when the message left it open, reverses the message's point, or replaces its specific instruction with a general one.
  - "dropped": nothing in the reply responds to this unit. A reply about a different subject drops every unit.

  Rules:
  - One entry per unit, with the unit's number.
  - Quote the part of the reply that is specific to the unit. One sentence of the reply rarely responds to several unrelated units.
  - A general "thank you for the feedback" or "understood" responds to no specific unit.
  """

  def statuses, do: @statuses

  def join_statuses, do: @join_statuses

  @spec units_for(String.t(), [map()], keyword()) :: {[unit()], map()}
  def units_for(message, teaching \\ [], opts \\ []) when is_binary(message) do
    reading = AskReading.units(message, opts)
    {constraints, response_units} = Enum.split_with(reading.units, &AskReading.constraint?/1)

    {asks, unverbatim} =
      Enum.reduce(response_units, {[], 0}, fn u, {kept, bad} ->
        case TeachingReading.verbatim_span(u.quote, message) do
          {:ok, words} -> {kept ++ [%{kind: u.kind, quote: words, ask: u.ask, from: "ask"}], bad}
          :error -> {kept, bad + 1}
        end
      end)

    taught =
      teaching
      |> Enum.flat_map(fn t ->
        with q when is_binary(q) <- Map.get(t, :quote) || Map.get(t, "quote"),
             {:ok, words} <- TeachingReading.verbatim_span(q, message) do
          kind = to_string(Map.get(t, :kind) || Map.get(t, "kind") || "teach")
          [%{kind: kind, quote: words, ask: @teaching_ask, from: "teach"}]
        else
          _ -> []
        end
      end)
      |> Enum.reject(fn t -> Enum.any?(asks, &overlap?(&1.quote, t.quote)) end)

    {asks ++ taught,
     %{
       ask_source: reading.source,
       ask_model: reading.model,
       ask_at_cap: Map.get(reading, :at_cap, false) == true,
       message_clipped: String.length(message) > AskReading.max_message_chars(),
       unverbatim: unverbatim,
       constraints:
         Enum.flat_map(constraints, fn c ->
           if TeachingReading.verbatim?(c.quote, message), do: [c.quote], else: []
         end)
     }}
  end

  defp overlap?(a, b) do
    ca = canon(a)
    cb = canon(b)
    String.contains?(ca, cb) or String.contains?(cb, ca)
  end

  defp canon(s), do: s |> String.downcase() |> String.replace(~r/\s+/u, " ") |> String.trim()

  @spec render_units([unit()]) :: String.t()
  def render_units(units) do
    units
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {u, i} ->
      ~s(#{i}. [#{u.kind}] "#{u.quote}" — a reply responds by: #{u.ask})
    end)
  end

  @spec messages(String.t(), [unit()], String.t()) :: [map()]
  def messages(message, units, reply) do
    [
      %{"role" => "system", "content" => String.trim(@system_prompt)},
      %{
        "role" => "user",
        "content" =>
          "MESSAGE:\n" <>
            String.slice(message, 0, @max_chars) <>
            "\n\nUNITS:\n" <>
            render_units(units) <> "\n\nREPLY:\n" <> String.slice(reply, 0, @max_chars)
      }
    ]
  end

  @impl Reading
  def purpose, do: :reply_coverage

  @impl Reading
  def question(%{message: message, units: units, reply: reply}),
    do: messages(message, units, reply)

  @impl Reading
  def cache_key(%{message: message, units: units, reply: reply}) do
    :crypto.hash(:sha256, [message, 0, render_units(units), 0, reply])
    |> Base.encode16(case: :lower)
  end

  def cache_key(_), do: nil

  @impl Reading
  def completion_opts,
    do: %{max_tokens: @max_tokens, temperature: @temperature, timeout_ms: @timeout_ms}

  @impl Reading
  def fallback(_), do: %{entries: [], source: :none, model: nil}

  @impl Reading
  def decode(raw, model \\ nil) when is_binary(raw) do
    case Crane.RoutedCompletion.decode_object(raw) do
      {:ok, %{"units" => entries}} when is_list(entries) ->
        {:ok, %{entries: Enum.flat_map(entries, &entry/1), source: :llm, model: model}}

      {:ok, other} ->
        {:error, {:bad_reading_shape, other}}

      {:error, reason} ->
        {:error, {:reading_not_json, reason}}
    end
  end

  defp entry(%{"n" => n} = e) when is_integer(n) do
    status = e |> Map.get("status") |> to_string() |> String.downcase() |> String.trim()
    quote = e |> Map.get("reply_quote") |> then(&if(is_binary(&1), do: String.trim(&1), else: ""))
    [%{n: n, status: status, reply_quote: String.slice(quote, 0, 1_200)}]
  end

  defp entry(_), do: []

  @spec grade([unit()], String.t(), map()) :: [graded()]
  def grade(units, reply, %{entries: entries}) when is_list(units) and is_binary(reply) do
    for {u, i} <- Enum.with_index(units, 1) do
      e = Enum.find(entries, &(&1.n == i))
      said = e && e.status

      quoted =
        e != nil and e.reply_quote != "" and TeachingReading.verbatim?(e.reply_quote, reply)

      status =
        cond do
          said not in @statuses -> "missing"
          said != "dropped" and not quoted -> "unquoted"
          said == "answered" and promise_only?(e.reply_quote) -> "deferred"
          true -> said
        end

      %{n: i, kind: u.kind, from: u.from, status: status, said: said, quoted: quoted}
    end
  end

  def grade(units, _reply, _answer) when is_list(units), do: []

  @spec record_of([map()] | term()) :: map()
  def record_of(turns) when is_list(turns) and turns != [] do
    finished = Enum.reject(turns, &unfinished_delegate?/1)
    produced = ReportCheck.effects(finished)

    last_produced =
      finished
      |> Enum.with_index()
      |> Enum.filter(fn {t, _} -> produced != [] and effect_observation?(t) end)
      |> List.last()
      |> case do
        {_, i} -> i
        nil -> -1
      end

    failed_after =
      finished
      |> Enum.with_index()
      |> Enum.any?(fn {t, i} ->
        i > last_produced and role(t) == "observation" and is_binary(tool_of(t)) and
          tool_of(t) != "done" and
          not ok?(content(t))
      end)

    %{
      source: :turns,
      tried:
        Enum.any?(turns, fn t ->
          role(t) == "tool_call" and is_binary(tool_of(t)) and tool_of(t) != "done"
        end),
      effects: ReportCheck.effects(turns),
      produced: produced,
      results: Enum.flat_map(turns, &delegated_result/1),
      failure: ReportCheck.last_failure(turns),
      failed_after: failed_after
    }
  rescue
    _ -> empty_record()
  end

  def record_of(_), do: empty_record()

  defp empty_record,
    do: %{
      source: :none,
      tried: false,
      effects: [],
      produced: [],
      results: [],
      failure: nil,
      failed_after: false
    }

  defp delegated_result(t) do
    with "observation" <- role(t),
         "delegate" <- tool_of(t),
         c when is_map(c) <- content(t),
         true <- ok?(c) and delegate_completed?(c),
         v when is_map(v) <- Map.get(c, :value) || Map.get(c, "value"),
         result when is_binary(result) and result != "" <-
           Map.get(v, :result) || Map.get(v, "result") do
      sub = Map.get(v, :sub_job_id) || Map.get(v, "sub_job_id")

      [
        "delegate ok" <>
          if(sub, do: " sub_job_id=#{sub}", else: "") <>
          " result=" <> String.slice(String.trim(result), 0, 80)
      ]
    else
      _ -> []
    end
  end

  @spec join([unit()], [graded()], String.t(), map()) :: {[graded()], map()}
  def join(units, graded, reply, record)
      when is_list(units) and is_list(graded) and is_binary(reply) and is_map(record) do
    denial = ReportCheck.denial?(reply)

    informed_decline =
      record.source == :turns and denial and record.tried and record.produced == []

    answered? = Enum.any?(graded, &(&1.status == "answered"))

    answer_in_hand =
      record.source == :turns and Map.get(record, :results, []) != [] and not record.failed_after and
        not answered?

    moved =
      Enum.map(graded, fn g ->
        cond do
          informed_decline and g.status == "dropped" and g.from == "ask" and
              g.kind in @dependent_kinds ->
            Map.merge(g, %{status: "declined", via: "record"})

          answer_in_hand and g.status == "declined" ->
            Map.merge(g, %{status: "withheld", via: "record"})

          true ->
            Map.put_new(g, :via, "critic")
        end
      end)

    {moved, %{joined: Enum.count(moved, &(&1.via == "record")), record: record, denial: denial}}
  end

  def join(_units, graded, _reply, _record) when is_list(graded),
    do:
      {Enum.map(graded, &Map.put_new(&1, :via, "critic")),
       %{joined: 0, record: empty_record(), denial: false}}

  defp unfinished_delegate?(t) do
    role(t) == "observation" and tool_of(t) == "delegate" and not delegate_completed?(content(t))
  end

  defp delegate_completed?(%{value: v}) when is_map(v), do: completed_value?(v)
  defp delegate_completed?(%{"value" => v}) when is_map(v), do: completed_value?(v)
  defp delegate_completed?(_), do: false

  defp completed_value?(v) do
    status = Map.get(v, :status) || Map.get(v, "status")

    Map.get(v, :completed) == true or Map.get(v, "completed") == true or
      to_string(status || "") in ["complete", "completed"]
  end

  defp effect_observation?(t) do
    role(t) == "observation" and tool_of(t) in ReportCheck.effect_tools() and ok?(content(t)) and
      not in_flight?(content(t))
  end

  defp role(%{role: r}), do: r
  defp role(%{"role" => r}), do: r
  defp role(_), do: nil

  defp content(%{content: c}), do: c
  defp content(%{"content" => c}), do: c
  defp content(_), do: nil

  defp tool_of(%{meta: meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(%{"meta" => meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(_), do: nil

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false

  @in_flight ~w(pending running queued in_progress)
  defp in_flight?(%{value: v}) when is_map(v),
    do: to_string(Map.get(v, :status) || Map.get(v, "status") || "") in @in_flight

  defp in_flight?(%{"value" => v}) when is_map(v),
    do: to_string(Map.get(v, :status) || Map.get(v, "status") || "") in @in_flight

  defp in_flight?(_), do: false

  @future_re ~r/\b(?:I|we)(?:'ll|’ll|\s+will|\s+shall|\s+am\s+going\s+to|'m\s+going\s+to)\b|\bwill\s+be\s+\w+ed\b/iu

  @spec promise_only?(String.t()) :: boolean()
  def promise_only?(quote) when is_binary(quote) do
    sentences =
      quote
      |> String.split(~r/(?<=[.!?])\s+/u, trim: true)
      |> Enum.reject(&(String.trim(&1) == ""))

    sentences != [] and Enum.all?(sentences, &Regex.match?(@future_re, &1))
  end

  def promise_only?(_), do: false

  @spec summary([graded()]) :: map()
  def summary(graded) do
    count = fn s -> Enum.count(graded, &(&1.status == s)) end
    n = length(graded)

    %{
      units: n,
      answered: count.("answered"),
      declined: count.("declined"),
      deferred: count.("deferred"),
      distorted: count.("distorted"),
      dropped: count.("dropped"),
      missing: count.("missing"),
      unquoted: count.("unquoted"),
      withheld: count.("withheld"),
      lost: count.("dropped") + count.("distorted"),
      unmet: count.("dropped") + count.("distorted") + count.("deferred") + count.("withheld"),
      drfr: if(n > 0, do: Float.round(count.("answered") / n, 3), else: nil)
    }
  end

  def enabled?, do: Application.get_env(:crane, :reply_coverage, true) != false

  def channels, do: Application.get_env(:crane, :reply_coverage_channels, @default_channels)

  @spec after_reply(
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          String.t() | nil,
          keyword()
        ) :: :ok
  def after_reply(message, reply, job_id, channel, opts \\ []) do
    if is_binary(message) and is_binary(reply) and is_binary(job_id) and
         String.trim(message) != "" and
         String.trim(reply) != "" and enabled?() and channel in channels() do
      run = fn -> observe(message, reply, job_id, channel, opts) end

      if Application.get_env(:crane, :reply_coverage_async, true),
        do: Crane.Background.start(:reply_coverage, run),
        else: run.()
    end

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc false
  def observe(message, reply, job_id, channel, opts \\ []) do
    {teaching, teaching_source} = teaching_units(message, channel, opts)

    {units, meta} =
      units_for(message, teaching, Keyword.take(opts, [:complete_fn]) ++ [job_id: job_id])

    {graded, critic} =
      case units do
        [] ->
          {[], %{source: :skipped, model: nil}}

        _ ->
          input = %{message: message, units: units, reply: reply}

          cover_opts =
            [job_id: job_id] ++
              if(opts[:coverage_fn], do: [complete_fn: opts[:coverage_fn]], else: [])

          answer = Reading.get(__MODULE__, input, cover_opts)
          {grade(units, reply, answer), Map.take(answer, [:source, :model])}
      end

    record = record_of(if(is_list(opts[:turns]), do: opts[:turns], else: buffer_turns(job_id)))
    {graded, joined} = join(units, graded, reply, record)

    payload =
      observation(
        units,
        graded,
        Map.merge(meta, %{teaching: teaching_source, join: joined}),
        critic
      )
      |> Map.put(:channel, channel)

    Crane.EventLog.append("job:#{job_id}", "reply_coverage", payload)
    record_unmet(channel, job_id, units, graded, opts)
    payload
  rescue
    _ -> :error
  catch
    _, _ -> :error
  end

  @spec observation([unit()], [graded()], map(), map()) :: map()
  def observation(units, graded, meta, critic) do
    rows =
      units
      |> Enum.with_index(1)
      |> Enum.map(fn {u, i} ->
        g = Enum.find(graded, %{}, &(&1.n == i))

        %{
          n: i,
          kind: u.kind,
          from: u.from,
          quote: String.slice(u.quote, 0, 160),
          status: Map.get(g, :status),
          said: Map.get(g, :said),
          quoted: Map.get(g, :quoted),
          via: Map.get(g, :via, "critic")
        }
      end)

    summary(graded)
    |> Map.put(:units, length(units))
    |> Map.merge(%{
      rows: rows,
      constraints: meta |> Map.get(:constraints, []) |> Enum.map(&String.slice(&1, 0, 160)),
      ask_source: Map.get(meta, :ask_source),
      ask_model: Map.get(meta, :ask_model),
      ask_at_cap: Map.get(meta, :ask_at_cap, false),
      message_clipped: Map.get(meta, :message_clipped, false),
      unverbatim: Map.get(meta, :unverbatim, 0),
      teaching: Map.get(meta, :teaching),
      critic_source: Map.get(critic, :source),
      critic_model: Map.get(critic, :model),
      joined: get_in(meta, [:join, :joined]) || 0,
      denial: get_in(meta, [:join, :denial]) || false,
      record: record_payload(get_in(meta, [:join, :record]))
    })
  end

  defp record_payload(%{} = r) do
    %{
      source: r.source,
      tried: r.tried,
      effects: Enum.map(r.effects, &String.slice(&1, 0, 160)),
      produced: Enum.map(r.produced, &String.slice(&1, 0, 160)),
      results: Enum.map(Map.get(r, :results, []), &String.slice(&1, 0, 160)),
      failure: r.failure && String.slice(r.failure, 0, 260),
      failed_after: r.failed_after
    }
  end

  defp record_payload(_),
    do: %{
      source: :none,
      tried: false,
      effects: [],
      produced: [],
      results: [],
      failure: nil,
      failed_after: false
    }

  @record_quote_clip 160
  @record_units_shown 4

  def record_enabled?, do: Application.get_env(:crane, :reply_coverage_record, true) != false

  @spec record_unmet(String.t(), String.t(), [unit()], [graded()], keyword()) :: :ok
  def record_unmet(channel, job_id, units, graded, opts) do
    conversation_id = opts[:conversation_id]
    unmet = unmet_units(units, graded)

    if unmet != [] and not is_nil(conversation_id) and record_enabled?() and
         Crane.Channels.ConversationHistory.enabled?(channel) do
      Crane.Channels.ConversationHistory.record(
        channel,
        conversation_id,
        "system",
        unmet_line(unmet, opts[:asked_at]),
        %{
          "path" => "coverage",
          "job_id" => job_id,
          "asked_at" => opts[:asked_at],
          "unmet" =>
            Enum.map(unmet, &%{"kind" => &1.kind, "status" => &1.status, "quote" => &1.quote})
        }
      )
    end

    :ok
  rescue
    _ -> :ok
  end

  @spec unmet_units([unit()], [graded()]) :: [map()]
  def unmet_units(units, graded) do
    for {u, i} <- Enum.with_index(units, 1),
        g = Enum.find(graded, &(&1.n == i)),
        g != nil and g.status in @unmet_statuses,
        do: %{kind: u.kind, status: g.status, quote: u.quote}
  end

  @spec unmet_line([map()], String.t() | nil) :: String.t()
  def unmet_line(unmet, asked_at) do
    at =
      if is_binary(asked_at) and String.length(asked_at) >= 16,
        do: " at " <> String.slice(asked_at, 11, 5),
        else: ""

    shown = Enum.take(unmet, @record_units_shown)

    more =
      case length(unmet) - length(shown) do
        0 -> ""
        n -> "; and #{n} more"
      end

    "[left unanswered by your reply to the message#{at} — a reading of that reply against the sender's words, not a tool record] " <>
      Enum.map_join(shown, "; ", fn u ->
        "\"" <> clip(u.quote) <> "\" (" <> unmet_phrase(u.status) <> ")"
      end) <>
      more <>
      ". A record of what was not answered then, not an instruction."
  end

  defp unmet_phrase("dropped"), do: "nothing in the reply responded"
  defp unmet_phrase("deferred"), do: "only promised for later"
  defp unmet_phrase("distorted"), do: "the reply responded to something else"

  defp unmet_phrase("withheld"),
    do: "declined, though the job's own record holds a finished result"

  defp unmet_phrase(other), do: other

  defp clip(text) do
    text = String.replace(text, ~r/\s+/u, " ")

    if String.length(text) > @record_quote_clip,
      do: String.slice(text, 0, @record_quote_clip) <> "…",
      else: text
  end

  defp buffer_turns(job_id) do
    case Crane.ContextBuffer.get(job_id) do
      turns when is_list(turns) -> turns
      _ -> []
    end
  rescue
    e ->
      Crane.FailSoft.record("reply_coverage.buffer_turns", e)
      []
  catch
    kind, reason ->
      Crane.FailSoft.record("reply_coverage.buffer_turns", {kind, reason})
      []
  end

  defp teaching_units(message, channel, opts) do
    cond do
      is_list(opts[:teaching]) ->
        {opts[:teaching], :given}

      not (Crane.Priors.Admission.enabled?() and channel in Crane.Priors.Admission.channels()) ->
        {[], :not_read}

      true ->
        wait =
          Application.get_env(:crane, :reply_coverage_teaching_wait_ms, @default_teaching_wait_ms)

        await_teaching(message, System.monotonic_time(:millisecond) + wait)
    end
  end

  defp await_teaching(message, deadline) do
    case Reading.peek(TeachingReading, message) do
      %{units: units} when is_list(units) ->
        {units, :memo}

      _ ->
        if System.monotonic_time(:millisecond) >= deadline do
          {[], :timeout}
        else
          Process.sleep(@teaching_poll_ms)
          await_teaching(message, deadline)
        end
    end
  end
end
