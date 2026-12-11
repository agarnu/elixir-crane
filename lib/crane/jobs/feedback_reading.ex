# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.FeedbackReading do
  @moduledoc """
  Reads one operator message to find the passages in which the operator judges results the
  assistant delivered, grouping each passage by the set of results it concerns. The language
  model is asked for units that quote each passage's first and last words, an optional phrase
  naming the results, and an optional open question. The reply is decoded into at most 12
  units, and the message is clipped to 12,000 characters before it is sent. Pointer matching
  is word-based and tolerates one differing word in pointers of four or more words, but never
  a difference involving negation, quantifier, or ordering words, and an about phrase that
  does not appear verbatim in the message is dropped.
  - units/2 returns a reading with units, source, model, and clipping flags, and an empty
    reading on any error.
  - cut/2 maps each unit's pointers back onto the message, giving the passage text and its
    byte span.
  - decode/2 parses the model's JSON reply into units.
  - messages/1 builds the system and user messages sent to the model.
  """

  @behaviour Crane.Jobs.Reading

  alias Crane.Jobs.{Reading, TeachingReading}

  @max_tokens 1_600
  @temperature 0.0
  @timeout_ms 60_000
  @max_message_chars 12_000
  @max_units 12
  @pointer_words 6

  @type unit :: %{
          about: String.t() | nil,
          starts: String.t(),
          ends: String.t(),
          open: String.t() | nil
        }
  @type reading :: %{
          units: [unit()],
          source: :llm | :none,
          model: String.t() | nil,
          at_cap: boolean(),
          message_clipped: boolean()
        }
  @system_prompt """
  You read one message the operator sent to an AI assistant that produces work in cycles (test runs, reports, drafts) and delivers the results. Find every passage in which the operator JUDGES results the assistant delivered: what they saw in them, what failed, what worked, which they prefer. Group the passages by which results they are about.

  Answer with a single JSON object and nothing else:
  {"units": [{"about": "<the operator's own words that say WHICH results the passage is about, copied exactly: a date, 'today', a subject, a test id>", "starts": "<the first 6 words of the passage, copied exactly>", "ends": "<the last 6 words of the passage, copied exactly>", "open": "<if the passage asks what the assistant intended, or leaves a point the assistant must settle, that one sentence copied exactly; otherwise an empty string>"}]}

  Rules:
  - One unit per set of results: one cycle, one day's results, one batch. A message that judges five days' results has five units; a message that judges one batch has one unit, however many points it makes about it.
  - The passage is everything the operator says about those results, from its first word to its last, as one contiguous stretch of the message. Do not include a request for new work that follows it.
  - A message, or a part of one, that judges nothing delivered is not a unit: a request for new work, an instruction about how to work, a general lesson with no results named, a question about something else. A message can have no unit: {"units": []}.
  - "about", "starts", "ends" and "open" are copied from the message exactly. Do not paraphrase, fix spelling or add words.
  - Units in the order they appear.
  """

  @spec messages(String.t()) :: [map()]
  def messages(text) when is_binary(text) do
    [
      %{"role" => "system", "content" => String.trim(@system_prompt)},
      %{"role" => "user", "content" => "Message:\n" <> String.slice(text, 0, @max_message_chars)}
    ]
  end

  @impl Reading
  def purpose, do: :feedback_reading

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
           at_cap: length(listed) > @max_units,
           message_clipped: false
         }}

      {:ok, other} ->
        {:error, {:bad_reading_shape, other}}

      {:error, reason} ->
        {:error, {:reading_not_json, reason}}
    end
  end

  defp unit(%{"starts" => s} = u) when is_binary(s) do
    starts = String.trim(s)

    if starts == "" do
      []
    else
      [%{about: str(u["about"]), starts: starts, ends: str(u["ends"]), open: str(u["open"])}]
    end
  end

  defp unit(_), do: []

  defp str(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> String.slice(t, 0, 600)
    end
  end

  defp str(_), do: nil

  @spec units(String.t() | term(), keyword()) :: reading()
  def units(message, opts \\ [])

  def units(message, opts) when is_binary(message) do
    case String.trim(message) do
      "" ->
        none()

      text ->
        Reading.get(__MODULE__, text, opts)
        |> normalize()
        |> Map.put(:message_clipped, String.length(text) > @max_message_chars)
    end
  rescue
    _ -> none()
  catch
    :exit, _ -> none()
  end

  def units(_, _), do: none()

  defp normalize(%{units: us} = r) when is_list(us),
    do: Map.merge(%{at_cap: false, message_clipped: false}, r)

  defp normalize(_), do: none()

  defp none, do: %{units: [], source: :none, model: nil, at_cap: false, message_clipped: false}

  @spec cut([unit()], String.t()) :: [map()]
  def cut(units, message) when is_list(units) and is_binary(message) do
    words = words(message)

    located =
      units
      |> Enum.map(fn u ->
        u = check_about(u, message)

        case locate(u.starts, words, 0) do
          {:ok, from, _to} -> Map.put(u, :from, from)
          :error -> Map.merge(u, %{passage: nil, why: "its first words are not in the message"})
        end
      end)

    starts =
      located
      |> Enum.flat_map(&if(Map.has_key?(&1, :from), do: [&1.from], else: []))
      |> Enum.sort()

    Enum.map(located, fn
      %{from: from} = u ->
        next = Enum.find(starts, byte_size(message), &(&1 > from))

        {to, end_found} =
          case u.ends && locate(u.ends, words, from) do
            {:ok, _f, to} when to > from -> {to, true}
            _ -> {next, false}
          end

        passage = message |> binary_part(from, to - from) |> String.trim()

        u
        |> Map.delete(:from)
        |> Map.merge(%{passage: passage, span: {from, to}, end_found: end_found})

      u ->
        u
    end)
  end

  defp check_about(%{about: nil} = u, _text), do: u

  defp check_about(%{about: about} = u, message) do
    if TeachingReading.verbatim?(about, message),
      do: u,
      else: Map.merge(u, %{about: nil, about_dropped: about})
  end

  defp locate(pointer, words, after_byte) do
    p = pointer |> words() |> Enum.map(&elem(&1, 0))
    n = length(p)
    pool = Enum.drop_while(words, fn {_, {pos, _}} -> pos < after_byte end)

    if n == 0 or length(pool) < n do
      :error
    else
      allowed = if n >= 4, do: 1, else: 0

      pool
      |> Enum.chunk_every(n, 1, :discard)
      |> Enum.find_value(:error, fn window ->
        diffs =
          window |> Enum.map(&elem(&1, 0)) |> Enum.zip(p) |> Enum.reject(fn {a, b} -> a == b end)

        if length(diffs) <= allowed and
             not Enum.any?(diffs, fn {a, b} -> guard?(a) or guard?(b) end) do
          {_, {start, _}} = hd(window)
          {_, {ls, ll}} = List.last(window)
          {:ok, start, ls + ll}
        end
      end)
    end
  end

  @guard_words ~w(not no never none nothing don't doesn't didn't isn't aren't won't can't cannot shouldn't mustn't without
                  always all every only any each must should more less most least better worse before after first last)
  defp guard?(w), do: w in @guard_words

  defp words(text) do
    ~r/[^\s]+/u
    |> Regex.scan(text, return: :index)
    |> Enum.map(fn [{pos, len}] -> {text |> binary_part(pos, len) |> canon_word(), {pos, len}} end)
    |> Enum.reject(fn {w, _} -> w == "" end)
  end

  defp canon_word(w) do
    w
    |> String.downcase()
    |> String.replace(~r/[‘’`´]/u, "'")
    |> String.replace(~r/[“”«»]/u, "\"")
    |> String.replace(~r/[–—]/u, "-")
    |> String.replace(~r/^[[:punct:]]+|[[:punct:]]+$/u, "")
  end

  def pointer_words, do: @pointer_words

  defdelegate reset(), to: Reading
end
