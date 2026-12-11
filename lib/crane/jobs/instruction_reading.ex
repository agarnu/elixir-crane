# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.InstructionReading do
  @moduledoc """
  Determines whether a message to the assistant instructs it to send its output somewhere, to
  withhold it, or says nothing about delivery, returning a stance of withhold, deliver, or
  unspecified along with the quoted clause that decides it. The stance comes from a language
  model reply that is parsed and validated. If the model is unavailable or the reply is
  malformed, a pattern-based fallback is used, and any failure yields unspecified instead of
  an error. It implements the Reading behaviour, delegating lookup and reset to the shared
  Reading module.

  - read_delivery/2 returns a reading map with delivery, quote, source, and model keys.
  - decode/2 parses a raw model reply into a reading or an error tuple.
  - regex_reading/1 applies the fallback patterns to text directly.
  - completion_opts/0 sets the token limit, temperature, and timeout.
  """

  @behaviour Crane.Jobs.Reading

  alias Crane.Jobs.Reading

  @max_tokens 200
  @temperature 0.0
  @timeout_ms 20_000
  @max_message_chars 4000

  @type stance :: :withhold | :deliver | :unspecified

  @type reading :: %{
          delivery: stance(),
          quote: String.t() | nil,
          source: :llm | :regex | :none,
          model: String.t() | nil
        }

  @system_prompt """
  You read one message a person sent to an assistant that can produce files and documents, and can SEND them to the person (or to other places). Your only job is to say what this message instructs about SENDING or DELIVERING the assistant's output.

  Answer with a single JSON object and nothing else:
  {"delivery": "withhold" | "deliver" | "unspecified", "quote": "<the exact words from the message that say so, or null>"}

  Rules:
  - "withhold": the message tells the assistant NOT to send, deliver, post, forward or push its result anywhere — e.g. "don't send it", "no need to send anything", "just tell me the path", "keep it on disk". This includes messages that ask for work but explicitly say not to deliver the outcome.
  - "deliver": the message asks the assistant to send, deliver, post or forward its result — e.g. "send me the file when it's done", "send it over", "deliver it here", "is it finished? please send it".
  - "unspecified": the message says nothing either way about sending the result. A request to produce something with no mention of sending is "unspecified" (do not assume delivery). A question, a comment or feedback is "unspecified".
  - "quote" is the verbatim clause from the message that decides it; copy it exactly, do not paraphrase. null when "unspecified".
  - Read only this message. Do not guess what earlier messages said.
  """

  @spec messages(String.t()) :: [map()]
  def messages(text) when is_binary(text) do
    [
      %{"role" => "system", "content" => String.trim(@system_prompt)},
      %{"role" => "user", "content" => "Message:\n" <> String.slice(text, 0, @max_message_chars)}
    ]
  end

  @impl Reading
  def purpose, do: :instruction_reading

  @impl Reading
  def question(text), do: messages(text)

  @impl Reading
  def completion_opts,
    do: %{max_tokens: @max_tokens, temperature: @temperature, timeout_ms: @timeout_ms}

  @impl Reading
  def fallback(text) when is_binary(text), do: regex_reading(text)
  def fallback(_), do: none()

  @impl Reading
  def decode(raw, model \\ nil) when is_binary(raw) do
    case Crane.RoutedCompletion.decode_object(raw) do
      {:ok, %{} = obj} ->
        case stance(Map.get(obj, "delivery")) do
          nil ->
            {:error, {:bad_reading_shape, obj}}

          :unspecified ->
            {:ok, %{delivery: :unspecified, quote: nil, source: :llm, model: model}}

          s ->
            {:ok,
             %{delivery: s, quote: quote_of(Map.get(obj, "quote")), source: :llm, model: model}}
        end

      {:error, reason} ->
        {:error, {:reading_not_json, reason}}
    end
  end

  defp stance(s) when is_binary(s) do
    case s |> String.trim() |> String.downcase() do
      "withhold" -> :withhold
      "deliver" -> :deliver
      "unspecified" -> :unspecified
      "none" -> :unspecified
      _ -> nil
    end
  end

  defp stance(_), do: nil

  defp quote_of(q) when is_binary(q) do
    case String.trim(q) do
      "" -> nil
      t -> String.slice(t, 0, 400)
    end
  end

  defp quote_of(_), do: nil

  @spec read_delivery(String.t() | term(), keyword()) :: reading()
  def read_delivery(message, opts \\ [])

  def read_delivery(message, opts) when is_binary(message) do
    case String.trim(message) do
      "" -> none()
      text -> Reading.get(__MODULE__, text, opts) |> normalize()
    end
  rescue
    _ -> none()
  catch
    :exit, _ -> none()
  end

  def read_delivery(_, _), do: none()

  defp normalize(%{delivery: d} = r) when d in [:withhold, :deliver, :unspecified], do: r
  defp normalize(_), do: none()

  @withhold_re ~r/\b(?:don'?t|do\s+not|never|no\s+need\s+to|without)\s+(?:\w+\s+){0,3}?(?:send|deliver|post|forward|push)(?:ing)?\b/i
  @deliver_re ~r/\b(?:send|deliver)\s+(?:it|them|me|that|this|the\s+\w+|over)\b/i

  @doc false
  def regex_reading(text) when is_binary(text) do
    cond do
      m = Regex.run(@withhold_re, text) ->
        %{delivery: :withhold, quote: hd(m), source: :regex, model: nil}

      m = Regex.run(@deliver_re, text) ->
        %{delivery: :deliver, quote: hd(m), source: :regex, model: nil}

      true ->
        none()
    end
  end

  defp none, do: %{delivery: :unspecified, quote: nil, source: :none, model: nil}

  defdelegate reset(), to: Reading
end
