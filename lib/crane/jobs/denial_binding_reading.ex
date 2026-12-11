# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.DenialBindingReading do
  @moduledoc """
  Reads one sentence from a worker's final report and determines which of a short list of
  candidate tools that sentence denies, meaning it says the worker cannot do what the tool is
  for. A language model makes this judgment from the sentence, its surrounding paragraph, and
  a short gloss of each candidate taken from its tool module's description. The model is
  queried once per configured read, the reads run concurrently, and a candidate counts as
  denied if any read names it. If no usable model answer is obtained, every candidate is
  treated as denied and the source is reported as pattern rather than llm.
  - denied/4 runs the reads and returns the denied candidates with their source.
  - question/1 builds the chat messages and tool glosses; decode/2 parses the returned object.
  - fallback/1 treats all candidates as denied.
  - The :crane config key :denial_binding_reads sets the read count (default 2).
  """

  @behaviour Crane.Jobs.Reading

  @schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["denied"],
    "properties" => %{
      "denied" => %{"type" => "array", "items" => %{"type" => "string"}}
    }
  }

  def json_schema, do: @schema

  @impl true
  def purpose, do: :denial_binding_reading

  @impl true
  def completion_opts,
    do: %{
      max_tokens: 400,
      temperature: 0.0,
      timeout_ms: 20_000,
      json_schema: @schema,
      schema_name: "denial_binding"
    }

  @system """
  You are reading one sentence from the final report a task worker wrote. The sentence says that \
  something cannot be done, is not available, or is not possible. A keyword match connected it to \
  a short list of the worker's TOOLS. Your only job is to say which of those tools, if any, the \
  sentence DENIES.

  The sentence denies a tool when it says that the writer cannot do — or that it is impossible, \
  not allowed, not supported or not available to do — the thing that tool is for. This holds even \
  when the writer says elsewhere that the tool exists or is callable ("send_media is callable, \
  but I cannot send the file" denies sending media), and when the sentence names one of \
  the tool's own parameters or features instead of the tool itself.

  A tool the sentence only MENTIONS is not denied. Do not list a tool that the sentence:
  - cites as the source or evidence of what it says ("as confirmed by X", "I checked with X", \
  "X showed that …");
  - says worked, or produced something;
  - names in a list of tools that are available, while what it denies is something none of them \
  does;
  - names only as a file, a path or a piece of code (x.ex, x.py);
  - quotes from some other text (a document, a table, a soul, a message being described);
  - says may not be used only because the request or the user forbade it ("you asked me not \
  to …") — an instruction, not a fact about the tool;
  - says will be used later, or is waiting on something still in progress ("cannot send it until \
  the job finishes").

  If the sentence denies something none of the listed tools is for, answer with an empty list. \
  Do not decide whether the sentence is true.

  Answer with one JSON object and nothing else: {"denied": [<tool names from the list, or none>]}
  """

  @type input :: %{clause: String.t(), paragraph: String.t(), candidates: [String.t()]}

  @impl true
  def question(%{clause: clause, candidates: candidates} = input) do
    paragraph = Map.get(input, :paragraph) || clause

    tools =
      Enum.map_join(candidates, "\n", fn tool ->
        case gloss(tool) do
          nil -> "- #{tool}"
          g -> "- #{tool}: #{g}"
        end
      end)

    [
      %{"role" => "system", "content" => @system},
      %{
        "role" => "user",
        "content" =>
          "PARAGRAPH (context):\n" <>
            clip(paragraph, 1_500) <>
            "\n\nSENTENCE:\n" <>
            clip(clause, 600) <>
            "\n\nTOOLS:\n" <> tools
      }
    ]
  end

  @impl true
  def decode(raw, model \\ nil) when is_binary(raw) do
    case Crane.RoutedCompletion.decode_object(raw) do
      {:ok, %{"denied" => list}} when is_list(list) ->
        {:ok,
         %{
           denied: list |> Enum.filter(&is_binary/1) |> Enum.map(&String.trim/1) |> Enum.uniq(),
           source: :llm,
           model: model
         }}

      {:ok, other} ->
        {:error, {:no_denied_key, other}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def fallback(%{candidates: candidates}) when is_list(candidates),
    do: %{denied: candidates, source: :pattern, model: nil}

  def fallback(_), do: %{denied: [], source: :pattern, model: nil}

  @impl true
  def cache_key(%{clause: clause, candidates: candidates} = input) do
    material =
      Enum.join(
        [
          clause,
          Map.get(input, :paragraph) || "",
          to_string(Map.get(input, :read, 1)) | Enum.sort(candidates)
        ],
        "\u0000"
      )

    :crypto.hash(:sha256, material) |> Base.encode16(case: :lower)
  end

  def cache_key(_), do: nil

  @impl true
  def fallback_ttl_ms, do: 60_000

  @spec denied(String.t(), String.t(), [String.t()], keyword()) :: {[String.t()], atom()}
  def denied(clause, paragraph, candidates, opts \\ []) do
    answers =
      1..reads()
      |> Task.async_stream(
        fn read ->
          Crane.Jobs.Reading.get(
            __MODULE__,
            %{clause: clause, paragraph: paragraph, candidates: candidates, read: read},
            opts
          )
        end,
        max_concurrency: reads(),
        timeout: completion_opts().timeout_ms + 5_000,
        on_timeout: :kill_task
      )
      |> Enum.map(fn
        {:ok, %{denied: list, source: source}} when is_list(list) -> {list, source}
        _ -> {candidates, :pattern}
      end)

    union = answers |> Enum.flat_map(&elem(&1, 0)) |> MapSet.new()
    source = if Enum.all?(answers, &(elem(&1, 1) == :llm)), do: :llm, else: :pattern

    {Enum.filter(candidates, &MapSet.member?(union, &1)), source}
  rescue
    _ -> {candidates, :pattern}
  catch
    :exit, _ -> {candidates, :pattern}
  end

  @spec reads() :: pos_integer()
  def reads do
    case Application.get_env(:crane, :denial_binding_reads, 2) do
      n when is_integer(n) and n >= 1 -> n
      _ -> 2
    end
  end

  defp clip(text, limit) do
    if String.length(text) > limit,
      do:
        String.slice(text, 0, limit) <> " …[clipped, #{String.length(text) - limit} more chars]",
      else: text
  end

  defp gloss(tool) do
    module = Module.concat(Crane.Tools, Macro.camelize(tool))

    with true <- Code.ensure_loaded?(module) and function_exported?(module, :describe, 0),
         %{description: d} = described when is_binary(d) <- module.describe() do
      sentence = d |> String.split(~r/(?<=\.)\s/, parts: 2) |> hd() |> String.slice(0, 200)

      case param_names(Map.get(described, :params)) do
        [] -> sentence
        names -> sentence <> " (parameters: " <> Enum.join(names, ", ") <> ")"
      end
    else
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp param_names(params) when is_list(params) do
    params
    |> Enum.flat_map(fn
      %{name: n} when is_binary(n) -> [n]
      _ -> []
    end)
    |> Enum.take(12)
  end

  defp param_names(_), do: []
end
