# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Priors.RelationReading do
  @moduledoc """
  Builds and reads the model's judgement of how two texts relate. Three modes cover a standing
  note checked against a person's quoted words (fidelity), a new note compared with an
  existing one (neighbour), and two records of earlier jobs (record). The module supplies the
  prompts and clipped message bodies, decodes the reply as a JSON object, and accepts only the
  labels allowed for that mode. Any failure, including a timeout or a crash, yields a result
  with relation :unknown instead of an error. Successful answers are cached under a SHA-256
  key of the inputs.

  - relation/2 returns the classification for a pair, with relation, why, source and model.
  - messages/1 builds the system and user messages for each mode.
  - decode/2 parses the model reply and rejects labels outside the allowed set.
  - cache_key/1 hashes the pair so identical inputs share one cached answer.
  - draw_models/0 reads the :prior_relation_reading_models application setting.
  """

  @behaviour Crane.Jobs.Reading

  alias Crane.Jobs.Reading

  @fidelity ~w(same narrower broader different opposite one_off)
  @neighbour ~w(unrelated agrees refines contradicts)

  @fidelity_prompt """
  MESSAGE is what a person sent to an AI assistant; WORDS are the part of it the assistant quoted. RECORD is the standing note the assistant wants to keep from them, to apply in LATER, DIFFERENT work. Say whether RECORD says what the person said. RECORD may use the rest of MESSAGE for context; what MESSAGE says elsewhere is not "added".

  Answer with a single JSON object and nothing else:
  {"relation": "same" | "narrower" | "broader" | "different" | "opposite" | "one_off", "why": "<one short clause>"}

  - "one_off": in MESSAGE, WORDS ask for, specify, approve or comment on the piece of work at hand (this image, these tests, this job) and give no rule for later work; RECORD turns them into a standing note anyway. Check this first.
  - "same": the same point with the same scope; rewording is fine.
  - "narrower": RECORD keeps only part of what WORDS say, and adds nothing.
  - "broader": RECORD applies the point beyond what the person said, e.g. MESSAGE is about one model, image or cycle and RECORD is about all of them.
  - "different": RECORD makes a point MESSAGE does not make, states as fact what MESSAGE offers as a possibility, or leaves out a condition that changes its meaning.
  - "opposite": RECORD says the reverse of what the person said.
  """

  @neighbour_prompt """
  EXISTING is a note an AI assistant already keeps about how to do its work. NEW is a note it is about to add. Say how NEW stands to EXISTING.

  Answer with a single JSON object and nothing else:
  {"relation": "unrelated" | "agrees" | "refines" | "contradicts", "why": "<one short clause>"}

  - "unrelated": they are about different subjects or different situations.
  - "agrees": same subject and the same claim; NEW restates EXISTING.
  - "refines": same subject; NEW adds detail, an exception, or a narrower case, and both can be followed together.
  - "contradicts": same subject and situation, and they cannot both be followed or both be true.
  """
  @record_prompt """
  EXISTING and NEW are two records an AI assistant keeps about its own past work. Each record describes ONE earlier job: the task it was given, the tools it used, and how THAT job ended (success, an unconfirmed claim of completion, partial, blocked, a report later found false, ...). Separate jobs ending differently, or using the tools in a different order, is normal and is NOT a contradiction, even when the task wording or the tools are the same. Each record's date and channel are part of its situation: words like "now", "today" or "here" in one record refer to that job's own day and channel. Say how NEW stands to EXISTING.

  Answer with a single JSON object and nothing else:
  {"relation": "unrelated" | "agrees" | "refines" | "contradicts", "why": "<one short clause>"}

  - "unrelated": they are about different tasks or different situations.
  - "agrees": same situation, and they teach the same thing.
  - "refines": same situation; NEW adds detail, another outcome, or a narrower case, and both records can be true together.
  - "contradicts": the two records state incompatible facts about the same thing in the world that should not differ from one job to the next (for example, one says a tool, file, path, capability or permission does not exist or is not allowed, and the other shows it existing, allowed, or used successfully in the same setting), so a person would have to decide which record is wrong.
  """
  @record_clip 12_000

  @spec messages(tuple()) :: [map()]
  def messages({:fidelity, words, record}), do: messages({:fidelity, words, record, words})

  def messages({:fidelity, words, record, message}) do
    [
      %{"role" => "system", "content" => String.trim(@fidelity_prompt)},
      %{
        "role" => "user",
        "content" =>
          "MESSAGE:\n#{clip(message, 4_000)}\n\nWORDS:\n#{clip(words)}\n\nRECORD:\n#{clip(record)}"
      }
    ]
  end

  def messages({:neighbour, existing, new}) do
    [
      %{"role" => "system", "content" => String.trim(@neighbour_prompt)},
      %{"role" => "user", "content" => "EXISTING:\n#{clip(existing)}\n\nNEW:\n#{clip(new)}"}
    ]
  end

  def messages({:record, existing, new}) do
    [
      %{"role" => "system", "content" => String.trim(@record_prompt)},
      %{
        "role" => "user",
        "content" => "EXISTING:\n#{marked_clip(existing)}\n\nNEW:\n#{marked_clip(new)}"
      }
    ]
  end

  defp clip(t, max \\ 2_000), do: t |> to_string() |> String.slice(0, max)

  defp marked_clip(t) do
    t = to_string(t)
    n = String.length(t)

    if n <= @record_clip,
      do: t,
      else:
        String.slice(t, 0, @record_clip) <> "\n[… #{n - @record_clip} more characters cut here]"
  end

  @impl Reading
  def purpose, do: :prior_relation_reading

  @impl Reading
  def question(pair), do: messages(pair)
  @default_draw_models nil

  @spec draw_models() :: [String.t()] | nil
  def draw_models,
    do: Application.get_env(:crane, :prior_relation_reading_models, @default_draw_models)

  @impl Reading
  def completion_opts do
    base = %{max_tokens: 300, temperature: 0.0, timeout_ms: 60_000, teaching_draw: true}

    case draw_models() do
      [_ | _] = only -> Map.put(base, :draw_models, only)
      _ -> base
    end
  end

  @impl Reading
  def cache_key({mode, a, b}) when is_atom(mode) and is_binary(a) and is_binary(b),
    do: cache_key({mode, a, b, ""})

  def cache_key({mode, a, b, c})
      when is_atom(mode) and is_binary(a) and is_binary(b) and is_binary(c),
      do: :crypto.hash(:sha256, Enum.join([mode, a, b, c], <<0>>)) |> Base.encode16(case: :lower)

  def cache_key(_), do: nil

  @impl Reading
  def fallback(_), do: unknown()

  @impl Reading
  def decode(raw, model \\ nil) when is_binary(raw) do
    case Crane.RoutedCompletion.decode_object(raw) do
      {:ok, %{"relation" => r} = obj} when is_binary(r) ->
        rel = r |> String.trim() |> String.downcase()

        if rel in @fidelity or rel in @neighbour do
          {:ok,
           %{
             relation: String.to_atom(rel),
             why: obj |> Map.get("why") |> why(),
             source: :llm,
             model: model
           }}
        else
          {:error, {:bad_relation, r}}
        end

      {:ok, other} ->
        {:error, {:bad_reading_shape, other}}

      {:error, reason} ->
        {:error, {:reading_not_json, reason}}
    end
  end

  defp why(w) when is_binary(w), do: w |> String.trim() |> String.slice(0, 300)
  defp why(_), do: nil

  @spec relation(tuple(), keyword()) :: map()
  def relation(pair, opts \\ [])

  def relation({:fidelity, words, record}, opts),
    do: relation({:fidelity, words, record, words}, opts)

  def relation(pair, opts)
      when is_tuple(pair) and elem(pair, 0) in [:fidelity, :neighbour, :record] do
    mode = elem(pair, 0)
    allowed = if mode == :fidelity, do: @fidelity, else: @neighbour

    case Reading.get(__MODULE__, pair, opts) do
      %{relation: :unknown} = r ->
        %{r | why: r[:why] || "no answer"}

      %{relation: rel} = r when is_atom(rel) ->
        if Atom.to_string(rel) in allowed,
          do: r,
          else: %{unknown() | why: "answer #{rel} does not fit a #{mode} pair"}

      _ ->
        unknown()
    end
  rescue
    _ -> unknown()
  catch
    :exit, _ -> unknown()
  end

  defp unknown, do: %{relation: :unknown, why: nil, source: :none, model: nil}
end
