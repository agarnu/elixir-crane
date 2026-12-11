# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ReadingBinding do
  @moduledoc """
  Checks a job's final reply against the tool results and parameters recorded in its turns. It
  flags clauses that state a decimal number or name a tool or label whose figures appear in no
  matching result, parameter, goal, or plan, and returns them as findings. Result rows come
  from successful observations, with numbers normalised so scaled forms like percentages and
  unit prefixes can match. Errors are recorded through the fail-soft helper and yield no
  findings. The check is controlled by the report_reading_binding application setting, enabled
  by default.
  - misstated/3 returns the findings for a reply, its turns, and an optional goal text
  - detail/1 renders a list of findings as a short readable sentence
  - subject/1 gives the label or tool name a finding is about
  """

  alias Crane.Jobs.NumberProvenance
  @num_re ~r/(?<![\w.\/-])([0-9]{1,3}(?:,[0-9]{3})+|[0-9]+)(\.[0-9]+)?(\s*%)?(?![\w\/-]|\.[0-9])/u
  @glued_re ~r/(?<![\w.\/-])([0-9]+)(\.[0-9]+)?(?=[A-Za-z°µ]{1,3}(?![\w]))/u
  @exponent_re ~r/(?<![\w.])([0-9]+(?:\.[0-9]+)?)[eE]([-+]?[0-9]{1,3})(?![\w])/u
  @max_digits 40
  @token_re ~r/(?<![\w.-])([A-Za-z0-9][A-Za-z0-9_.-]*[A-Za-z0-9_])(?![\w-])/u
  @strip [
    ~r/\bjob-\d+(?:-[0-9a-f]+)?\b/iu,
    ~r/\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b/iu,
    ~r/\b\d{4}-\d{2}-\d{2}(?:[T ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:Z|[+-]\d{2}:?\d{2})?)?\b/u,
    ~r/\b\d{1,2}:\d{2}(?::\d{2}(?:\.\d+)?)?\b/u
  ]
  @not_label [
    ~r/\A\d+(?:\.\d+)?[A-Za-z%]{1,3}\z/u,
    ~r/\A[vV]\d+(?:\.\d+)*\z/u,
    ~r/\A\d+(?:\.\d+)?e-?\d+\z/iu,
    ~r/\A[0-9a-f]{7,}\z/iu,
    ~r/\A\d{2,5}[x×]\d{2,5}\z/u
  ]

  @clause_break ~r/;\s+|(?<=[.!?])\s+/u
  @bookkeeping ~w(done planning notebook similarity_retrieval reflexion fork_seed priors)
  @any_factors [100.0, 0.01, 1000.0, 0.001]
  @large_factors [1.0e-6, 1.0e-9, 1 / 1024.0, 1 / 1_048_576.0, 1 / 1_073_741_824.0]
  @rows_shown 4
  @row_clip 200
  @steps_shown 6

  @type finding :: %{
          clause: String.t(),
          kind: :invented | :borrowed,
          labels: [String.t()],
          tools: [String.t()],
          said: [String.t()],
          unbacked: [String.t()],
          tool: String.t() | nil,
          step: non_neg_integer() | nil,
          row: String.t() | nil,
          rows: non_neg_integer(),
          steps: [non_neg_integer()]
        }

  @spec misstated(term(), [map()], term()) :: [finding()]
  def misstated(result_text, turns, goal_text \\ nil)

  def misstated(result_text, turns, goal_text) when is_binary(result_text) and is_list(turns) do
    if Application.get_env(:crane, :report_reading_binding, true) do
      turns = Enum.filter(turns, &is_map/1)
      rows = result_rows(turns)

      if Enum.any?(rows, fn {_, _, _, nums} -> Enum.any?(nums, &decimal?/1) end) do
        find(result_text, turns, rows, goal_text)
      else
        []
      end
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("reading_binding.misstated", e)
      []
  end

  def misstated(_, _, _), do: []

  @spec detail([finding()]) :: String.t()
  def detail([]), do: ""

  def detail(findings) do
    {shown, rest} = Enum.split(findings, @rows_shown)

    spelled =
      Enum.map_join(shown, "; ", fn f ->
        "#{subject(f)}: the reply says #{Enum.join(f.said, ", ")}" <>
          case f do
            %{row: row, tool: tool} when is_binary(row) and row != "" ->
              " — #{tool}#{step_note(f.step)} returned \"#{clip(row)}\"" <>
                if(f.rows > 1,
                  do: " (the newest of #{f.rows} result rows naming it#{steps_note(f.steps)})",
                  else: ""
                )

            %{tool: tool} when is_binary(tool) ->
              " — no result of #{tool} in this job holds #{Enum.join(f.unbacked, ", ")}"

            _ ->
              ""
          end
      end)

    more =
      case rest do
        [] -> ""
        _ -> "; and #{length(rest)} more (#{Enum.map_join(rest, ", ", &subject/1)})"
      end

    "#{length(findings)} #{if length(findings) == 1, do: "row", else: "rows"} — " <>
      spelled <> more
  end

  @spec subject(finding()) :: String.t()
  def subject(%{labels: [label | _]}), do: label
  def subject(%{tools: [tool | _]}), do: tool
  def subject(_), do: "a row"

  defp find(result_text, turns, rows, goal_text) do
    result_nums = Enum.flat_map(rows, fn {_, _, _, nums} -> nums end)
    param_nums = param_numbers(turns)
    other_nums = text_numbers(goal_text) ++ plan_numbers(turns)

    rows_by_label =
      rows
      |> Enum.filter(fn {_, _, _, nums} -> Enum.any?(nums, &decimal?/1) end)
      |> Enum.reduce(%{}, fn {_, _, text, _} = row, acc ->
        Enum.reduce(labels(text), acc, fn label, acc ->
          Map.update(acc, label, [row], &[row | &1])
        end)
      end)

    tool_nums =
      rows
      |> Enum.reject(fn {_, tool, _, _} -> tool in @bookkeeping end)
      |> Enum.group_by(fn {_, tool, _, _} -> tool end, fn {_, _, _, nums} -> nums end)
      |> Map.new(fn {tool, nums} -> {tool, List.flatten(nums)} end)
      |> Map.filter(fn {tool, nums} ->
        String.contains?(tool, "_") and Enum.any?(nums, &decimal?/1)
      end)

    result_index = index(result_nums)
    param_index = index(param_nums)
    other_index = index(other_nums)

    findings =
      result_text
      |> clauses()
      |> Enum.flat_map(fn clause ->
        claims = claims(clause)

        labs =
          if claims == [],
            do: [],
            else: clause |> labels() |> Enum.filter(&Map.has_key?(rows_by_label, &1))

        tools =
          if claims == [],
            do: [],
            else: tool_nums |> Map.keys() |> Enum.filter(&names?(clause, &1)) |> Enum.sort()

        if claims == [] or (labs == [] and tools == []) do
          []
        else
          bound_rows = Enum.flat_map(labs, &Map.fetch!(rows_by_label, &1))

          bound =
            index(
              Enum.flat_map(bound_rows, fn {_, _, _, nums} -> nums end) ++
                Enum.flat_map(tools, &Map.fetch!(tool_nums, &1))
            )

          matched? = Enum.any?(claims, &matches?(&1, bound))

          unbacked =
            Enum.reject(claims, fn c ->
              matches?(c, bound) or matches?(c, result_index) or matches?(c, param_index)
            end)

          invented = Enum.reject(unbacked, &matches?(&1, other_index))

          kind =
            cond do
              matched? or unbacked == [] -> nil
              invented != [] -> :invented
              true -> :borrowed
            end

          if kind do
            {step, tool, row} =
              case bound_rows do
                [{step, tool, text, _} | _] -> {step, tool, text}
                [] -> {nil, hd(tools), nil}
              end

            steps =
              bound_rows
              |> Enum.map(&elem(&1, 0))
              |> Enum.reject(&is_nil/1)
              |> Enum.uniq()
              |> Enum.sort()

            [
              %{
                clause: String.trim(clause),
                kind: kind,
                labels: labs,
                tools: tools,
                said: Enum.map(claims, &raw/1),
                unbacked: Enum.map(unbacked, &raw/1),
                tool: tool,
                step: step,
                row: row,
                rows: length(bound_rows),
                steps: steps
              }
            ]
          else
            []
          end
        end
      end)

    if Enum.any?(findings, &(&1.kind == :invented)), do: findings, else: []
  end

  defp result_rows(turns) do
    Enum.flat_map(turns, fn t ->
      meta = field(t, :meta) || %{}
      tool = field(meta, :tool_name)
      content = field(t, :content)

      if field(t, :role) == "observation" and is_binary(tool) and tool != "done" and
           NumberProvenance.evidence?(t) and
           is_map(content) and field(content, :ok) == true do
        content
        |> field(:value)
        |> rows([])
        |> Enum.reverse()
        |> Enum.map(fn {text, nums} -> {field(meta, :step), tool, text, nums} end)
      else
        []
      end
    end)
  end

  defp rows(v, acc) when is_binary(v) do
    if String.valid?(v), do: line_rows(v, acc), else: acc
  end

  defp rows(%Decimal{} = d, acc), do: rows(Decimal.to_string(d, :normal), acc)
  defp rows(%_{} = struct, acc), do: rows(Map.from_struct(struct), acc)

  defp rows(%{} = map, acc) do
    {acc, texts, nums} =
      Enum.reduce(map, {acc, [], []}, fn {k, v}, {acc, texts, nums} ->
        key = key_text(k)
        v = if is_struct(v, Decimal), do: Decimal.to_string(v, :normal), else: v

        cond do
          is_map(v) or is_list(v) or is_tuple(v) ->
            sub = rows(v, [])
            {[{key, Enum.flat_map(sub, &elem(&1, 1))} | sub ++ acc], texts, nums}

          is_boolean(v) or is_nil(v) ->
            {acc, texts, nums}

          is_number(v) ->
            {acc, [key <> " " <> to_string(v) | texts], [number(v) | nums]}

          is_binary(v) ->
            if String.contains?(v, "\n") or byte_size(v) > @row_clip,
              do: {rows(v, acc), texts, nums},
              else: {acc, [key <> " " <> v | texts], numbers(v) ++ nums}

          is_atom(v) ->
            {acc, [key <> " " <> Atom.to_string(v) | texts], nums}

          true ->
            {acc, texts, nums}
        end
      end)

    if texts == [], do: acc, else: [{texts |> Enum.reverse() |> Enum.join(" "), nums} | acc]
  end

  defp rows(t, acc) when is_tuple(t), do: rows(Tuple.to_list(t), acc)

  defp rows(list, acc) when is_list(list) do
    scalar? = fn v ->
      (is_number(v) or is_binary(v) or is_atom(v)) and
        not (is_binary(v) and String.contains?(v, "\n"))
    end

    if list != [] and Enum.all?(list, scalar?) do
      nums =
        Enum.flat_map(list, fn
          v when is_number(v) -> [number(v)]
          v when is_binary(v) -> numbers(v)
          _ -> []
        end)

      [{Enum.map_join(list, " ", &to_string/1), nums} | acc]
    else
      Enum.reduce(list, acc, &rows/2)
    end
  rescue
    _ -> acc
  end

  defp rows(_, acc), do: acc

  defp line_rows(v, acc) do
    trimmed = String.trim_leading(v)

    decoded =
      if String.starts_with?(trimmed, ["{", "["]) do
        case Jason.decode(v) do
          {:ok, d} when is_map(d) or is_list(d) -> d
          _ -> nil
        end
      end

    if decoded do
      rows(decoded, acc)
    else
      v
      |> String.split("\n")
      |> Enum.reduce(acc, fn line, acc ->
        if String.trim(line) == "", do: acc, else: [{line, numbers(line)} | acc]
      end)
    end
  end

  defp key_text(k) when is_binary(k), do: k
  defp key_text(k) when is_atom(k), do: Atom.to_string(k)
  defp key_text(k), do: inspect(k)

  defp param_numbers(turns) do
    ok = ok_by_step(turns)

    Enum.flat_map(turns, fn t ->
      meta = field(t, :meta) || %{}
      tool = field(meta, :tool_name)

      if field(t, :role) == "tool_call" and is_binary(tool) and tool not in ["done", "file_write"] and
           not NumberProvenance.model_text_tool?(tool) and
           Map.get(ok, {field(meta, :step), tool}) == true do
        t |> field(:content) |> call_params() |> leaf_numbers([])
      else
        []
      end
    end)
  end

  defp plan_numbers(turns) do
    Enum.flat_map(turns, fn t ->
      if field(t, :role) in ["plan", "context_summary"],
        do: leaf_numbers(field(t, :content), []),
        else: []
    end)
  end

  defp text_numbers(text) when is_binary(text), do: numbers(text)
  defp text_numbers(other), do: leaf_numbers(other, [])

  defp ok_by_step(turns) do
    for t <- turns, field(t, :role) == "observation", into: %{} do
      meta = field(t, :meta) || %{}
      content = field(t, :content)

      {{field(meta, :step), field(meta, :tool_name)},
       is_map(content) and field(content, :ok) == true}
    end
  end

  defp call_params(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{} = m} -> field(m, :params) || %{}
      _ -> %{}
    end
  end

  defp call_params(%{} = content), do: field(content, :params) || %{}
  defp call_params(_), do: %{}

  defp leaf_numbers(v, acc) when is_boolean(v) or is_nil(v), do: acc
  defp leaf_numbers(v, acc) when is_number(v), do: [number(v) | acc]
  defp leaf_numbers(v, acc) when is_binary(v), do: numbers(v) ++ acc
  defp leaf_numbers(%Decimal{} = d, acc), do: numbers(Decimal.to_string(d, :normal)) ++ acc
  defp leaf_numbers(%_{} = s, acc), do: leaf_numbers(Map.from_struct(s), acc)

  defp leaf_numbers(%{} = m, acc),
    do: Enum.reduce(m, acc, fn {_k, v}, a -> leaf_numbers(v, a) end)

  defp leaf_numbers(l, acc) when is_list(l), do: Enum.reduce(l, acc, &leaf_numbers/2)
  defp leaf_numbers(t, acc) when is_tuple(t), do: leaf_numbers(Tuple.to_list(t), acc)
  defp leaf_numbers(_, acc), do: acc

  defp clean(text), do: Enum.reduce(@strip, text, &Regex.replace(&1, &2, " "))

  defp numbers(text) when is_binary(text) do
    if String.valid?(text) do
      text = clean(text)

      plain =
        @num_re
        |> Regex.scan(text)
        |> Enum.flat_map(fn
          [_, int, fraction | _] -> [parse(int, fraction) | comma_fields(int, fraction)]
          [_, int] -> [parse(int, "") | comma_fields(int, "")]
        end)

      glued =
        @glued_re
        |> Regex.scan(text)
        |> Enum.map(fn
          [_, int, fraction | _] -> parse(int, fraction)
          [_, int] -> parse(int, "")
        end)

      exponent =
        @exponent_re
        |> Regex.scan(text)
        |> Enum.map(fn [whole | _] ->
          case Float.parse(whole) do
            {f, ""} when f < 1.0e30 -> number(f)
            _ -> nil
          end
        end)

      Enum.reject(plain ++ glued ++ exponent, &is_nil/1)
    else
      []
    end
  end

  defp comma_fields(int, fraction) do
    case String.split(int, ",") do
      [_] ->
        []

      fields ->
        {last, firsts} = List.pop_at(fields, -1)
        [parse(last, fraction) | Enum.map(firsts, &parse(&1, ""))]
    end
  end

  defp claims(clause) do
    @num_re
    |> Regex.scan(clean(clause))
    |> Enum.flat_map(fn
      [_, _int, _fraction, pct | _] when pct != "" ->
        []

      [_, int, fraction | _] when fraction != "" ->
        case parse(int, fraction) do
          nil -> []
          n -> [{n, String.replace(int, ",", "") <> fraction}]
        end

      _ ->
        []
    end)
  end

  defp raw({_, written}), do: written

  defp parse(int, fraction) do
    digits = String.trim_leading(fraction, ".")
    all = String.replace(int, ",", "") <> digits
    if byte_size(all) <= @max_digits, do: {String.to_integer(all), byte_size(digits)}
  end

  defp number(n) when is_integer(n), do: {abs(n), 0}

  defp number(f) when is_float(f) do
    s = :erlang.float_to_binary(abs(f), [:short])

    s =
      if String.contains?(s, "e"),
        do: :erlang.float_to_binary(abs(f), [{:decimals, 15}, :compact]),
        else: s

    case String.split(s, ".", parts: 2) do
      [i, fr] -> parse(i, "." <> fr)
      [i] -> parse(i, "")
    end
  end

  defp decimal?({m, places}), do: places > 0 and rem(m, pow10(places)) != 0

  defp index(nums) do
    nums = Enum.uniq(nums)
    {nums, for({m, p} = n <- nums, m >= 10 * pow10(p) or decimal?(n), do: m / pow10(p))}
  end

  defp matches?({{v, p}, _written}, {nums, floats}) do
    Enum.any?(nums, fn {m, q} ->
      if q <= p do
        m * pow10(p - q) == v
      else
        d = pow10(q - p)
        m * 2 >= v * d * 2 - d and m < (v + 1) * d
      end
    end) or
      (
        unit = 1 / pow10(p)
        value = v / pow10(p)
        lo = value - unit / 2 - 1.0e-12
        hi = value + unit
        within? = fn x -> x >= lo and x < hi end

        Enum.any?(floats, fn t ->
          Enum.any?(@any_factors, &within?.(t * &1)) or
            (t >= 1000.0 and Enum.any?(@large_factors, &within?.(t * &1)))
        end)
      )
  end

  defp pow10(0), do: 1
  defp pow10(n) when n > 0, do: Integer.pow(10, n)

  defp labels(text) when is_binary(text) do
    @token_re
    |> Regex.scan(if(String.valid?(text), do: clean(text), else: ""), capture: :all_but_first)
    |> Enum.map(fn [tok] -> String.trim(tok, ".") end)
    |> Enum.filter(&label?/1)
    |> Enum.uniq()
  end

  defp labels(_), do: []

  defp label?(tok) do
    byte_size(tok) >= 3 and Regex.match?(~r/[A-Za-z]/u, tok) and
      (Regex.match?(~r/\d/u, tok) or Regex.match?(~r/\A[a-z]+(?:_[a-z]+)+\z/u, tok)) and
      not Enum.any?(@not_label, &Regex.match?(&1, tok))
  end

  defp names?(clause, tool),
    do: Regex.match?(~r/(?<![\w-])#{Regex.escape(tool)}(?![\w-])/u, clause)

  defp clauses(text) do
    text
    |> String.split(~r/\n+/u, trim: true)
    |> Enum.flat_map(&String.split(&1, @clause_break, trim: true))
    |> Enum.reject(&(String.trim(&1) == ""))
  end

  defp steps_note([]), do: ""

  defp steps_note(steps) do
    {shown, rest} = Enum.split(steps, @steps_shown)

    ", steps " <>
      Enum.join(shown, ", ") <> if(rest == [], do: "", else: " and #{length(rest)} more")
  end

  defp step_note(nil), do: ""
  defp step_note(step), do: " (step #{step})"

  defp clip(text) do
    text = String.trim(text)
    if String.length(text) > @row_clip, do: String.slice(text, 0, @row_clip) <> "…", else: text
  end

  defp field(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(_, _), do: nil
end
