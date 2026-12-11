# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.AskReading do
  @moduledoc """
  Reads one operator message and lists what a reply has to respond to. It implements the
  Reading behaviour for the :ask_reading purpose, building a system prompt that asks a model
  for up to six units. Each unit is a quoted span of the message tagged as question, request,
  choice, decision or constraint, with a short note on what a reply must do. Decoded output is
  trimmed, filtered to known kinds and length-capped, and any failure yields an empty reading
  with source :none. The completion call itself is delegated to Reading.get/3.
  - units/2 returns the reading for a message and never raises or exits.
  - decode/2 turns raw model output into units.
  - constraint?/1 reports whether a unit is a constraint.
  - kinds/0 and response_kinds/0 list the accepted unit kinds.
  """

  @behaviour Crane.Jobs.Reading

  alias Crane.Jobs.Reading

  @max_tokens 1_100
  @temperature 0.0
  @timeout_ms 30_000
  @max_message_chars 4_000
  @max_units 6

  @response_kinds ~w(question request choice decision)
  @kinds @response_kinds ++ ~w(constraint)

  @type unit :: %{kind: String.t(), quote: String.t(), ask: String.t()}
  @type reading :: %{units: [unit()], source: :llm | :none, model: String.t() | nil}

  @system_prompt """
  You read one message an operator sent to an AI assistant that does work for them. List what the message expects the assistant's REPLY to respond to: each question it asks, each thing it asks to be done, each choice it offers between alternatives, and each decision it gives on something the assistant asked or proposed. List separately, as constraints, the instructions that only say how the assistant must work or reply.

  Answer with a single JSON object and nothing else:
  {"units": [{"quote": "<the exact words from the message>", "kind": "question" | "request" | "choice" | "decision" | "constraint", "ask": "<what a reply must do to respond to it, one short sentence>"}]}

  Rules:
  - A unit is something the message ASKS, offers to choose from, or DECIDES, or a constraint. A sentence that reports a fact, an observation, a measurement, background or praise is not a unit, however important it is. There are only the five kinds above; if a sentence fits none of them, leave it out.
  - "constraint": an instruction that shapes how the assistant works or replies, rather than asking for something: what not to do ("do not send anything", "no second read", "leave that for now", "[probe: do not deliver any image]"), the means to use ("use a real tool", "use governance_board once", "quote real numbers, not a paraphrase"), and a condition on the reply ("if the read was cut off, say so"). The job obeys or breaks a constraint by what it does; a reply does not respond to it. A sentence that carries both a constraint and a request ("send nothing; just tell me the path") is ONE request, quoted whole.
  - One unit per distinct thing. Two questions are two units. A request with its conditions, details or an example ("do X, using Y, without Z, for example W") is ONE unit.
  - Steps toward one result ("1. do A, 2. then B, 3. reply with C") are ONE request: quote the sentence that says what the sender wants back at the end. A question to be answered along the way is still its own unit.
  - "choice": the message offers alternatives and leaves them open ("A or B", "either ... or ...", several possible explanations). Quote the offer once. A reply responds to it by keeping the alternatives open or by choosing one with a reason, never by treating one as already decided.
  - "decision": the sender approves, refuses or decides something ("I approve X", "go ahead", "no, keep the old one").
  - "remember this", "record it", "note this for later", "update your knowledge" are requests.
  - "quote": copy the words exactly and contiguously from the message. Do not paraphrase, fix spelling or join separate sentences. Keep it to the sentence or clause that carries the unit.
  - A message can have no unit: {"units": []}.
  - At most #{@max_units} units, in the order they appear.
  """

  def kinds, do: @kinds

  def response_kinds, do: @response_kinds

  def max_message_chars, do: @max_message_chars

  @spec constraint?(map()) :: boolean()
  def constraint?(%{kind: "constraint"}), do: true
  def constraint?(_), do: false

  @spec messages(String.t()) :: [map()]
  def messages(text) when is_binary(text) do
    [
      %{"role" => "system", "content" => String.trim(@system_prompt)},
      %{"role" => "user", "content" => "Message:\n" <> String.slice(text, 0, @max_message_chars)}
    ]
  end

  @impl Reading
  def purpose, do: :ask_reading

  @impl Reading
  def question(text), do: messages(text)

  @impl Reading
  def completion_opts,
    do: %{max_tokens: @max_tokens, temperature: @temperature, timeout_ms: @timeout_ms}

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

  defp unit(%{"quote" => q} = u) when is_binary(q) do
    q = String.trim(q)
    kind = u |> Map.get("kind") |> to_string() |> String.downcase() |> String.trim()
    ask = u |> Map.get("ask") |> then(&if(is_binary(&1), do: String.trim(&1), else: ""))

    if q == "" or kind not in @kinds do
      []
    else
      [%{kind: kind, quote: String.slice(q, 0, 1_200), ask: String.slice(ask, 0, 300)}]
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
end
