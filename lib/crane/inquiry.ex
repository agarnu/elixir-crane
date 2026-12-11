# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Inquiry do
  @moduledoc """
  Defines an inquiry, a structured set of questions one party asks another, along with its
  status, answers, and provenance. The module owns the field schema: lower_snake_case names,
  the types text, choice, list, boolean and number, at most 12 fields, and at least two
  options for choice fields. It also validates and types submitted answers, and treats an
  unknown answer as valid only when a note is given. Answer basis claims are checked by
  looking for quoted text in supplied source strings, and each answer is marked as verified,
  unverified, or having no quote. The module also bounds context text, renders the questions
  as a numbered plain-text form, and builds a view map of the record. Statuses are open,
  answered, declined, undeliverable, and expired.
  - fields/1 validates and normalises a question list
  - validate_answers/2 checks answers against the fields
  - verify_grounding/2 checks quoted basis text against sources
  - render_form/1 renders fields as numbered text
  - view/1 returns the record as a map
  """

  @types ~w(text choice list boolean number)
  @max_fields 12
  @max_context 6_000
  @name_format ~r/^[a-z][a-z0-9_]{0,39}$/

  @enforce_keys [:id, :from, :to, :topic, :fields]
  defstruct [
    :id,
    :from,
    :to,
    :topic,
    :fields,
    :context,
    :ref,
    :from_job,
    :answer_job,
    :answered_by,
    :via,
    :reason,
    :asked_at,
    :closed_at,
    :expires_at,
    :evidence,
    status: :open,
    answers: %{},
    unknown: [],
    repeats: 0
  ]

  @type field :: %{
          name: String.t(),
          question: String.t(),
          type: String.t(),
          required: boolean(),
          options: [String.t()]
        }
  @type status :: :open | :answered | :declined | :undeliverable | :expired
  @type t :: %__MODULE__{}

  def types, do: @types
  def max_fields, do: @max_fields

  @spec fields(term()) :: {:ok, [field()]} | {:error, [String.t()]}
  def fields(list) when is_list(list) and list != [] do
    normalised = list |> Enum.with_index(1) |> Enum.map(&field/1)
    names = for {:ok, f} <- normalised, do: f.name

    problems =
      Enum.flat_map(normalised, fn
        {:error, ps} -> ps
        _ -> []
      end) ++
        for(n <- Enum.uniq(names -- Enum.uniq(names)), do: "field '#{n}' is asked twice") ++
        if(length(list) > @max_fields,
          do: ["#{length(list)} fields; one inquiry asks at most #{@max_fields}"],
          else: []
        )

    if problems == [], do: {:ok, for({:ok, f} <- normalised, do: f)}, else: {:error, problems}
  end

  def fields(_),
    do:
      {:error,
       [
         "questions must be a non-empty list of fields: [{name, question, type?, required, options}, …]"
       ]}

  defp field({%{} = raw, i}) do
    f = Map.new(raw, fn {k, v} -> {to_string(k), v} end)
    name = f |> Map.get("name") |> to_string() |> String.trim()

    question =
      (Map.get(f, "question") || Map.get(f, "description")) |> to_string() |> String.trim()

    type = (Map.get(f, "type") || "text") |> to_string() |> String.trim() |> String.downcase()

    options =
      f
      |> Map.get("options")
      |> List.wrap()
      |> Enum.map(&(&1 |> to_string() |> String.trim()))
      |> Enum.reject(&(&1 == ""))

    problems =
      [
        not Regex.match?(@name_format, name) &&
          "field #{i}: name '#{name}' must be lower_snake_case (a-z, 0-9, _; starts with a letter; max 40)",
        question == "" &&
          "field #{i} ('#{name}'): question is required — what exactly is being asked",
        type not in @types &&
          "field #{i} ('#{name}'): type '#{type}' is not one of #{Enum.join(@types, ", ")}",
        type == "choice" and length(options) < 2 &&
          "field #{i} ('#{name}'): a choice needs at least two options"
      ]
      |> Enum.filter(&is_binary/1)

    if problems == [],
      do:
        {:ok,
         %{
           name: name,
           question: question,
           type: type,
           required: Map.get(f, "required", true) != false,
           options: options
         }},
      else: {:error, problems}
  end

  defp field({other, i}),
    do: {:error, ["field #{i} is not an object: #{inspect(other, limit: 5)}"]}

  @spec validate_answers([field()], term()) ::
          {:ok, %{answers: map(), unknown: [map()]}} | {:error, [String.t()]}
  def validate_answers(fields, %{} = answers) do
    given = Map.new(answers, fn {k, v} -> {to_string(k), v} end)
    names = Enum.map(fields, & &1.name)

    extra =
      for k <- Map.keys(given),
          k not in names,
          do: "'#{k}' was not asked — the fields are: #{Enum.join(names, ", ")}"

    read =
      Enum.map(fields, fn f ->
        case Map.fetch(given, f.name) do
          :error when f.required ->
            {:error,
             "#{f.name} is required: #{f.question} (answer it, or answer {\"unknown\": true, \"note\": why})"}

          :error ->
            :skip

          {:ok, raw} ->
            answer(f, raw)
        end
      end)

    problems = extra ++ for({:error, p} <- read, do: p)

    if problems == [] do
      {:ok,
       %{
         answers: for({:ok, name, a} <- read, into: %{}, do: {name, a}),
         unknown: for({:unknown, name, note} <- read, do: %{name: name, note: note})
       }}
    else
      {:error, problems}
    end
  end

  def validate_answers(_fields, _),
    do: {:error, ["answers must be an object keyed by field name"]}

  defp answer(f, raw) do
    {value, basis, grounded, unknown?, note} =
      case raw do
        %{} = m ->
          m = Map.new(m, fn {k, v} -> {to_string(k), v} end)

          {Map.get(m, "value"), text(Map.get(m, "basis")), Map.get(m, "grounded") == true,
           Map.get(m, "unknown") == true or
             (is_nil(Map.get(m, "value")) and Map.has_key?(m, "note")), text(Map.get(m, "note"))}

        s when is_binary(s) ->
          if String.downcase(String.trim(s)) in ["unknown", "i do not know", "i don't know"],
            do: {nil, nil, false, true, nil},
            else: {s, nil, false, false, nil}

        other ->
          {other, nil, false, false, nil}
      end

    cond do
      unknown? ->
        {:unknown, f.name, note || basis || "no reason given"}

      true ->
        case typed(f, value) do
          {:ok, v} ->
            {:ok, f.name, %{value: v, basis: basis, grounded: grounded and is_binary(basis)}}

          {:error, why} ->
            {:error, "#{f.name}: #{why}"}
        end
    end
  end

  defp typed(%{type: "text"}, v) when is_binary(v) do
    if String.trim(v) == "",
      do: {:error, "is empty — answer it or say it is unknown"},
      else: {:ok, String.trim(v)}
  end

  defp typed(%{type: "text"}, v) when is_number(v) or is_boolean(v), do: {:ok, to_string(v)}

  defp typed(%{type: "choice", options: options}, v) when is_binary(v) do
    case Enum.find(options, &(String.downcase(&1) == String.downcase(String.trim(v)))) do
      nil -> {:error, "'#{v}' is not one of the options: #{Enum.join(options, ", ")}"}
      o -> {:ok, o}
    end
  end

  defp typed(%{type: "list"}, v) when is_list(v) do
    items = v |> Enum.map(&(&1 |> to_string() |> String.trim())) |> Enum.reject(&(&1 == ""))

    if items == [],
      do: {:error, "is an empty list — answer it or say it is unknown"},
      else: {:ok, items}
  end

  defp typed(%{type: "list"} = f, v) when is_binary(v),
    do: typed(f, String.split(v, ~r/\s*[|\n]\s*|,\s+/))

  defp typed(%{type: "boolean"}, v) when is_boolean(v), do: {:ok, v}

  defp typed(%{type: "boolean"}, v) when is_binary(v) do
    case String.downcase(String.trim(v)) do
      t when t in ["true", "yes"] -> {:ok, true}
      f when f in ["false", "no"] -> {:ok, false}
      _ -> {:error, "'#{v}' is not a boolean (true/false)"}
    end
  end

  defp typed(%{type: "number"}, v) when is_number(v), do: {:ok, v}

  defp typed(%{type: "number"}, v) when is_binary(v) do
    case Float.parse(String.trim(v)) do
      {n, ""} -> {:ok, if(n == trunc(n), do: trunc(n), else: n)}
      _ -> {:error, "'#{v}' is not a number"}
    end
  end

  defp typed(%{type: type}, v), do: {:error, "#{inspect(v, limit: 5)} is not a #{type}"}

  defp text(nil), do: nil

  defp text(v) do
    case v |> to_string() |> String.trim() do
      "" -> nil
      s -> String.slice(s, 0, 600)
    end
  end

  @min_quote 12

  @spec verify_grounding(map(), [String.t() | nil]) :: map()
  def verify_grounding(answers, sources) when is_map(answers) do
    haystack = sources |> Enum.filter(&is_binary/1) |> Enum.map_join("\n", &normalise/1)

    Map.new(answers, fn {name, a} ->
      quotes = quotations(a[:basis])

      check =
        cond do
          quotes == [] -> "no_quote"
          Enum.any?(quotes, &String.contains?(haystack, &1)) -> "verified"
          true -> "unverified"
        end

      {name,
       a
       |> Map.put(:claimed_grounded, a[:grounded] == true)
       |> Map.put(:grounded, check == "verified")
       |> Map.put(:basis_check, check)}
    end)
  end

  defp quotations(nil), do: []

  defp quotations(basis) when is_binary(basis) do
    ~r/'([^'\n]{#{@min_quote},})'|"([^"\n]{#{@min_quote},})"|“([^”\n]{#{@min_quote},})”|‘([^’\n]{#{@min_quote},})’/u
    |> Regex.scan(basis, capture: :all_but_first)
    |> Enum.map(fn groups -> groups |> Enum.find(&(&1 != "")) |> to_string() end)
    |> Enum.map(fn q ->
      q |> normalise() |> String.trim_trailing(".") |> String.trim_trailing("…") |> String.trim()
    end)
    |> Enum.filter(&(String.length(&1) >= @min_quote))
  end

  defp normalise(text),
    do: text |> String.downcase() |> String.replace(~r/\s+/u, " ") |> String.trim()

  @spec bound_context(term()) :: String.t() | nil
  def bound_context(nil), do: nil

  def bound_context(text) do
    case text |> to_string() |> String.trim() do
      "" -> nil
      s -> String.slice(s, 0, @max_context)
    end
  end

  @spec render_form([field()]) :: String.t()
  def render_form(fields) do
    fields
    |> Enum.with_index(1)
    |> Enum.map_join("\n", fn {f, i} ->
      kind =
        case f.type do
          "choice" -> "one of: " <> Enum.join(f.options, " | ")
          "list" -> "a list"
          t -> t
        end

      "#{i}. #{f.name} (#{kind}#{if f.required, do: "", else: ", optional"}) — #{f.question}"
    end)
  end

  @spec view(t()) :: map()
  def view(%__MODULE__{} = q) do
    %{
      id: q.id,
      status: q.status,
      from: q.from,
      to: q.to,
      topic: q.topic,
      fields: Enum.map(q.fields, & &1.name),
      answers: q.answers,
      unknown: q.unknown,
      answered_by: q.answered_by,
      via: q.via,
      reason: q.reason,
      asked_at: q.asked_at,
      closed_at: q.closed_at,
      repeats: q.repeats,
      evidence: q.evidence
    }
  end
end
