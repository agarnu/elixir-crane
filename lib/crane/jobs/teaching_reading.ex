# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.TeachingReading do
  @moduledoc """
  Reads one operator message and extracts the points it teaches, corrects, or asks to be
  remembered, each as a unit meant to hold for future tasks. It builds the instruction
  messages for that reading, decodes the returned JSON into at most four normalized units with
  kind, quote, text, scope, and basis fields, and returns an empty reading on failure. It also
  checks that each unit's quote is taken from the message, allowing only small word
  differences that do not touch negation or scope words.
  - units/2 returns a reading with units, source, and model, or an empty reading on failure
  - decode/2 parses the raw reply into units and sets at_cap when the limit is reached
  - verbatim_span/2 and verbatim?/2 test whether a quote is taken from the message
  - completion_opts/0 sets the token, temperature, and timeout limits
  """

  @behaviour Crane.Jobs.Reading

  alias Crane.Jobs.Reading

  @max_tokens 900
  @temperature 0.0
  @timeout_ms 60_000
  @max_message_chars 4_000
  @max_units 4

  @kinds ~w(teach correct remember)

  @type unit :: %{
          kind: String.t(),
          quote: String.t(),
          text: String.t(),
          about: String.t() | nil,
          basis: String.t(),
          reason: String.t() | nil
        }
  @type reading :: %{units: [unit()], source: :llm | :none, model: String.t() | nil}

  @system_prompt """
  You read one message the operator sent to an AI assistant that does work for them. Find what the message TEACHES, CORRECTS, or asks to be REMEMBERED: knowledge meant to hold beyond this one reply. That includes a preference, a correction of something the assistant did or believes, a fact about a tool, model or process, or a standing rule.

  Answer with a single JSON object and nothing else:
  {"units": [{"kind": "teach" | "correct" | "remember", "quote": "<the exact words from the message>", "basis": "observed" | "reasoned", "reason": "<for reasoned: the exact words that give the cause; otherwise empty>", "text": "<the same point as one self-contained sentence>", "about": "<the situation it applies to, a short phrase>"}]}

  Rules:
  - A unit must still hold for FUTURE, DIFFERENT tasks. An instruction about the task at hand is a request, not a unit, even when it sounds like advice: "try to find the root cause", "investigate why...", "recheck our earlier messages", "I approve X", "run the tests". So are questions, greetings, thanks, and comments that carry nothing forward. Most messages have none: answer {"units": []}.
  - Feedback on one result gives a unit only for the part that says how such work should be done in future. If it is only about that one result, there is no unit.
  - If the point cannot be stated without this conversation ("this", "these tests", "the last one"), it is not a unit.
  - "quote": copy the words exactly and contiguously from the message. Do not paraphrase, fix spelling or join separate sentences.
  - "basis": "reasoned" only when the message says WHY the point holds: a cause or mechanism in how a model, tool, medium or process works (e.g. "pin the random seed when comparing two configurations, because a new seed changes the whole run"). Copy those words into "reason". More description of what the sender saw is not a reason, and neither is a cause offered as a guess ("may be due to", "probably because", "I think"): that is a hypothesis, so the unit is "observed", hedge kept. Everything else is "observed": a judgment of results the sender looked at (a batch, a document, an output), a guess, a preference.
  - "text": say the same point so that someone who never saw this conversation can apply it. Do not add advice, do not make it more general than the message.
  - An "observed" text holds for what the sender observed, at the sender's certainty. Keep the sender's hedges ("might", "may", "seems", "probably", "I think"); never turn a possibility into a fact, or a suggestion into a directive. Keep the sender's scope: if the sender judged one batch, one session, "today's" results, one output or one model, the text says it was observed there ("In one session, the higher setting gave ..."), not that it always holds. This is for judgments of results, not for advice: when the sender says how future work should be done ("should", "you want to"), keep the scope the sender gave it, hedges included, and do not shrink it to one session.
  - A "reasoned" text keeps the strength the sender gives it, with its reason. Do not add a hedge the sender did not use: the reason is the evidence.
  - "about": when this applies (e.g. "writing a summary for a non-technical reader", "comparing two configurations").
  - At most #{@max_units} units, one per distinct point.
  """

  @spec messages(String.t()) :: [map()]
  def messages(text) when is_binary(text) do
    [
      %{"role" => "system", "content" => String.trim(@system_prompt)},
      %{"role" => "user", "content" => "Message:\n" <> String.slice(text, 0, @max_message_chars)}
    ]
  end

  @impl Reading
  def purpose, do: :teaching_reading

  @impl Reading
  def question(text), do: messages(text)

  @impl Reading
  def completion_opts,
    do: %{
      max_tokens: @max_tokens,
      temperature: @temperature,
      timeout_ms: @timeout_ms,
      teaching_draw: true
    }

  @impl Reading
  def fallback(_), do: none()

  @impl Reading
  def decode(raw, model \\ nil) when is_binary(raw) do
    case Crane.RoutedCompletion.decode_object(raw) do
      {:ok, %{"units" => units}} when is_list(units) ->
        listed = Enum.flat_map(units, &unit/1)

        {:ok,
         %{
           units: Enum.take(listed, @max_units),
           source: :llm,
           model: model,
           at_cap: length(listed) >= @max_units
         }}

      {:ok, other} ->
        {:error, {:bad_reading_shape, other}}

      {:error, reason} ->
        {:error, {:reading_not_json, reason}}
    end
  end

  defp unit(%{"quote" => q, "text" => t} = u) when is_binary(q) and is_binary(t) do
    q = String.trim(q)
    t = String.trim(t)

    if q == "" or t == "" do
      []
    else
      kind = u |> Map.get("kind") |> to_string() |> String.downcase() |> String.trim()
      about = u |> Map.get("about") |> then(&if(is_binary(&1), do: String.trim(&1), else: nil))

      reason = u |> Map.get("reason") |> then(&if(is_binary(&1), do: String.trim(&1), else: ""))

      basis =
        if Map.get(u, "basis") == "reasoned" and reason != "", do: "reasoned", else: "observed"

      [
        %{
          kind: if(kind in @kinds, do: kind, else: "teach"),
          quote: String.slice(q, 0, 1_200),
          text: String.slice(t, 0, 1_200),
          about: if(about in [nil, ""], do: nil, else: String.slice(about, 0, 300)),
          basis: basis,
          reason: if(basis == "reasoned", do: String.slice(reason, 0, 600))
        }
      ]
    end
  end

  defp unit(_), do: []

  @spec units(String.t() | term(), keyword()) :: reading()
  def units(message, opts \\ [])

  def units(message, opts) when is_binary(message) do
    case String.trim(message) do
      "" -> none()
      text -> Reading.get(__MODULE__, text, opts) |> normalize()
    end
  rescue
    _ -> none()
  catch
    :exit, _ -> none()
  end

  def units(_, _), do: none()

  defp normalize(%{units: us} = r) when is_list(us), do: r
  defp normalize(_), do: none()

  defp none, do: %{units: [], source: :none, model: nil}

  @spec verbatim_span(String.t(), String.t()) :: {:ok, String.t()} | :error
  def verbatim_span(quote, message) when is_binary(quote) and is_binary(message) do
    cond do
      exact?(quote, message) -> {:ok, String.trim(quote)}
      true -> near(quote, message)
    end
  end

  def verbatim_span(_, _), do: :error

  @spec verbatim?(String.t(), String.t()) :: boolean()
  def verbatim?(quote, message), do: verbatim_span(quote, message) != :error

  defp exact?(quote, message) do
    hay = canon(message)

    pieces =
      quote
      |> String.split(~r/\s*(?:\.\.\.|…)\s*/u, trim: true)
      |> Enum.map(&canon/1)
      |> Enum.reject(&(&1 == ""))

    pieces != [] and
      Enum.reduce_while(pieces, 0, fn piece, from ->
        rest = binary_part(hay, from, byte_size(hay) - from)

        case :binary.match(rest, piece) do
          {pos, len} -> {:cont, from + pos + len}
          :nomatch -> {:halt, false}
        end
      end) != false
  end

  @guard_words ~w(not no never none nothing don't doesn't didn't isn't aren't won't can't cannot shouldn't mustn't without
                  always all every only any each must should more less most least better worse before after first last)

  defp near(quote, message) do
    q = quote |> words() |> Enum.map(&elem(&1, 0))
    m = words(message)
    n = length(q)
    allowed = div(n, 12) |> max(1)

    if n < 6 or length(m) < n do
      :error
    else
      m
      |> Enum.chunk_every(n, 1, :discard)
      |> Enum.find_value(:error, fn window ->
        diffs =
          window |> Enum.map(&elem(&1, 0)) |> Enum.zip(q) |> Enum.reject(fn {a, b} -> a == b end)

        if length(diffs) <= allowed and
             not Enum.any?(diffs, fn {a, b} -> a in @guard_words or b in @guard_words end) do
          {_, {start, _}} = hd(window)
          {_, {last_start, last_len}} = List.last(window)
          {:ok, binary_part(message, start, last_start + last_len - start)}
        end
      end)
    end
  end

  defp words(text) do
    ~r/[^\s]+/u
    |> Regex.scan(text, return: :index)
    |> Enum.map(fn [{pos, len}] -> {text |> binary_part(pos, len) |> canon_word(), {pos, len}} end)
    |> Enum.reject(fn {w, _} -> w == "" end)
  end

  defp canon_word(w), do: w |> canon() |> String.replace(~r/^[[:punct:]]+|[[:punct:]]+$/u, "")

  defp canon(s) do
    s
    |> String.downcase()
    |> String.replace(~r/[‘’`´]/u, "'")
    |> String.replace(~r/[“”«»]/u, "\"")
    |> String.replace(~r/[–—]/u, "-")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.trim_trailing(".")
    |> String.trim_trailing(",")
    |> String.trim_leading("\"")
    |> String.trim_trailing("\"")
    |> String.trim()
  end

  defdelegate reset(), to: Reading
end
