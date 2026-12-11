# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RequestReading do
  @moduledoc """
  Reads one user message to work out how many separate artefacts it asks the assistant to
  produce now. It asks a language model for a JSON list of deliverables, each with a
  description and a kind (image, file, text, check, send or other), and decodes the reply into
  a reading with a count, the item descriptions and the source of the answer. If the model
  reading is unavailable, it falls back to a regex count of requested outputs. Results go
  through the shared Reading cache, and requested/2 and requested_count/2 return an empty
  reading on blank input, errors or exits.
  - purpose/0 names the reading as :request_reading.
  - completion_opts/0 sets max_tokens 600, temperature 0.0 and a 20 second timeout.
  - fallback_ttl_ms/0 is 30 seconds.
  - decode/2 turns a raw model reply into the reading shape or an error tuple.
  """

  @behaviour Crane.Jobs.Reading

  require Logger

  alias Crane.Jobs.Obligations
  alias Crane.Jobs.Reading

  @max_tokens 600
  @temperature 0.0
  @timeout_ms 20_000
  @max_message_chars 4000

  @type kind :: :image | :file | :text | :check | :send | :other

  @type reading :: %{
          count: pos_integer() | nil,
          items: [String.t()],
          source: :llm | :regex | :none,
          model: String.t() | nil,
          all_items: [{String.t(), kind() | nil}]
        }

  @kinds %{
    "image" => :image,
    "file" => :file,
    "text" => :text,
    "check" => :check,
    "send" => :send,
    "other" => :other
  }

  @system_prompt """
  You read one message a person sent to an assistant that can produce files, documents and other artefacts. Your only job is to list the SEPARATE deliverables the message asks the assistant to produce NOW.

  Answer with a single JSON object and nothing else:
  {"deliverables": [{"what": "<short description of this one deliverable>", "distinct_by": "<what makes it a separate deliverable from the others: subject, style, model, size, ...>", "kind": "<image | file | text | check | send | other>"}], "count": <number of deliverables>}

  Rules:
  - One entry per distinct artefact the sender wants produced. "Two images: a fox and a heron" is 2. "Now two more, one in English and one in French" is 2. "One of a fox, and one of a heron" is 2. "An image of two herons" is 1 (one image). "Three variations of the same portrait" is 3.
  - Count only what this message asks to be produced. Do not count things the sender describes as already made, things they ask about, or the reply itself. A message that asks for nothing to be produced (a question, a comment, feedback, a thank-you) has "deliverables": [] and "count": 0.
  - "The same again", "another one", "redo it" is 1 unless the message says how many.
  - One picture is ONE deliverable however many requirements it must meet (size, proportions, print quality, style, composition, where the title goes). Requirements, constraints and preferences are not deliverables.
  - Do not invent details that are not in the message; a description may be short.
  - "kind" says how the deliverable comes to exist. "image": a new picture the assistant must generate or render — a drawing, photo, wallpaper, variation, upscale, or an edited version of an existing picture. "file": a file the assistant must write, copy or convert that is not a picture. "text": something written in the reply itself — an answer, explanation, assessment, recommendation, a prompt or settings to use, a list. "check": a comparison, verification, measurement or inspection of something that already exists. "send": delivering an artefact that already exists, unchanged. "other": anything else. A message that asks for a picture AND a comparison of it has two deliverables, one "image" and one "check".
  """

  @spec messages(String.t()) :: [map()]
  def messages(text) when is_binary(text) do
    [
      %{"role" => "system", "content" => String.trim(@system_prompt)},
      %{"role" => "user", "content" => "Message:\n" <> String.slice(text, 0, @max_message_chars)}
    ]
  end

  @impl Reading
  def purpose, do: :request_reading

  @impl Reading
  def question(text), do: messages(text)

  @impl Reading
  def completion_opts,
    do: %{max_tokens: @max_tokens, temperature: @temperature, timeout_ms: @timeout_ms}

  @impl Reading
  def fallback(text) when is_binary(text), do: regex_reading(text)
  def fallback(_), do: none()
  @impl Reading
  def fallback_ttl_ms, do: 30_000

  @spec read(String.t(), keyword()) ::
          {:ok, %{count: non_neg_integer(), items: [String.t()], model: String.t() | nil}}
          | {:error, term()}
  def read(text, opts \\ []) when is_binary(text), do: Reading.read(__MODULE__, text, opts)

  @doc false
  @impl Reading
  def decode(raw, model \\ nil) when is_binary(raw) do
    case Crane.RoutedCompletion.decode_object(raw) do
      {:ok, %{} = obj} ->
        all_items =
          case Map.get(obj, "deliverables") do
            list when is_list(list) ->
              list
              |> Enum.map(fn
                %{"what" => w} = d when is_binary(w) -> {String.trim(w), kind_of(d)}
                w when is_binary(w) -> {String.trim(w), nil}
                _ -> nil
              end)
              |> Enum.reject(fn
                nil -> true
                {"", _} -> true
                _ -> false
              end)

            _ ->
              []
          end

        items =
          if Enum.any?(all_items, fn {_, k} -> not is_nil(k) end),
            do: for({w, :image} <- all_items, do: w),
            else: for({w, _} <- all_items, do: w)

        count =
          case Map.get(obj, "count") do
            n when is_integer(n) and n >= 0 ->
              n

            n when is_float(n) and n >= 0 ->
              trunc(n)

            s when is_binary(s) ->
              with {n, ""} <- Integer.parse(String.trim(s)), do: max(n, 0), else: (_ -> nil)

            _ ->
              nil
          end

        cond do
          all_items != [] ->
            {:ok,
             %{
               count: length(items),
               items: items,
               all_items: all_items,
               model: model,
               source: :llm
             }}

          is_integer(count) ->
            {:ok, %{count: count, items: [], all_items: [], model: model, source: :llm}}

          true ->
            {:error, {:bad_reading_shape, obj}}
        end

      {:error, reason} ->
        {:error, {:reading_not_json, reason}}
    end
  end

  @spec requested(String.t() | term(), keyword()) :: reading()
  def requested(message, opts \\ [])

  def requested(message, opts) when is_binary(message) do
    case String.trim(message) do
      "" -> none()
      text -> Reading.get(__MODULE__, text, opts) |> normalize()
    end
  rescue
    _ -> none()
  catch
    :exit, _ -> none()
  end

  def requested(_, _), do: none()

  @spec requested_count(String.t() | term(), keyword()) :: pos_integer() | nil
  def requested_count(message, opts \\ []), do: requested(message, opts).count
  defp normalize(%{count: n} = reading) when is_integer(n) and n > 0, do: reading
  defp normalize(%{} = reading), do: %{reading | count: nil}
  defp normalize(_), do: none()

  defp regex_reading(text) do
    case Obligations.requested_outputs(text) do
      n when is_integer(n) -> %{count: n, items: [], all_items: [], source: :regex, model: nil}
      _ -> none()
    end
  end

  defp none, do: %{count: nil, items: [], all_items: [], source: :none, model: nil}

  defp kind_of(%{"kind" => k}) when is_binary(k),
    do: Map.get(@kinds, k |> String.trim() |> String.downcase())

  defp kind_of(_), do: nil

  @doc false
  defdelegate ensure_table(), to: Reading

  @spec reset() :: :ok
  defdelegate reset(), to: Reading
end
