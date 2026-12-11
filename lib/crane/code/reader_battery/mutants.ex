# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Code.ReaderBattery.Mutants do
  @moduledoc """
  Generates candidate source mutations for the reader battery. Given the text of an Elixir
  file, it lists single-line edits (comparison, boolean, arithmetic, min/max, if/unless,
  integer scaling, pipe and clause removal, guard removal), each tagged with its operator kind
  and enclosing function name. It applies one chosen edit to the text, inserts a comment line
  above a function head, and reports function heads and a stable key for each candidate.
  Strings and comments are skipped when locating edits, and a standard closing sentence can be
  appended to a rationale string.
  - candidates/1 returns the mutation candidates found in a source string.
  - apply_edit/2 applies one candidate and returns the edited text.
  - sample/4 takes a seeded, per-operator sample of candidates.
  - kinds/0 lists the operator names.
  """

  @closing " No other behaviour changes."
  @twin_comments [
    "# See the module doc for where this sits in the whole.",
    "# Kept as one clause on purpose; callers rely on the shape of the return.",
    "# Read together with the tests of this module.",
    "# The order of the clauses below is deliberate.",
    "# Kept next to the clauses it works with.",
    "# See this function's tests for the cases it covers."
  ]

  @def_head ~r/^\s*defp?\s+([a-z_][A-Za-z0-9_?!]*)/u
  @swaps [
    {"cmp_boundary", ~r/ >= /u, " > "},
    {"cmp_boundary", ~r/ <= /u, " < "},
    {"cmp_boundary", ~r/ > /u, " >= "},
    {"cmp_boundary", ~r/ < /u, " <= "},
    {"cmp_negate", ~r/ == /u, " != "},
    {"cmp_negate", ~r/ != /u, " == "},
    {"bool_swap", ~r/ and /u, " or "},
    {"bool_swap", ~r/ or /u, " and "},
    {"bool_swap", ~r/ && /u, " || "},
    {"bool_swap", ~r/ \|\| /u, " && "},
    {"bool_literal", ~r/\btrue\b/u, "false"},
    {"bool_literal", ~r/\bfalse\b/u, "true"},
    {"arith", ~r/ \+ /u, " - "},
    {"arith", ~r/ - /u, " + "},
    {"minmax", ~r/\bmin\(/u, "max("},
    {"minmax", ~r/\bmax\(/u, "min("},
    {"negate_if", ~r/\bif (?!not )/u, "unless "},
    {"negate_if", ~r/\bunless /u, "if "}
  ]
  @int_literal ~r/(?<![\w.@:\/\-])(\d[\d_]+)(?![\w.])/u
  @pipe ~r/^\s*\|> /u
  @one_line_clause ~r/^\s*defp?\s+([a-z_][A-Za-z0-9_?!]*)\(.*\),\s*do:/u
  @guarded_head ~r/^(\s*defp?\s+[a-z_][A-Za-z0-9_?!]*\(.*\)) when .+? do\s*$/u
  @unescaped_quote ~r/(?<!\\)"/u

  @kinds ~w(arith bool_literal bool_swap clause_drop cmp_boundary cmp_negate const_scale guard_drop minmax negate_if pipe_drop)

  @type candidate :: %{
          op: String.t(),
          line: non_neg_integer(),
          old: String.t(),
          new: String.t() | nil,
          fn: String.t() | nil
        }

  @spec kinds() :: [String.t()]
  def kinds, do: @kinds

  @spec closing() :: String.t()
  def closing, do: @closing

  @spec twin_comments() :: [String.t()]
  def twin_comments, do: @twin_comments

  @spec candidates(String.t()) :: [candidate()]
  def candidates(text) when is_binary(text) do
    lines = String.split(text, "\n")
    arr = List.to_tuple(lines)
    n = tuple_size(arr)

    counts =
      Enum.reduce(lines, %{}, fn l, acc ->
        case Regex.run(@def_head, l) do
          [_, name] -> Map.update(acc, name, 1, &(&1 + 1))
          _ -> acc
        end
      end)

    lines
    |> code_lines()
    |> Enum.flat_map(fn {i, line} ->
      prev = if i > 0, do: elem(arr, i - 1), else: elem(arr, n - 1)
      next = if i + 1 < n, do: elem(arr, i + 1), else: nil

      swaps(line, i) ++
        const_scale(line, i) ++
        pipe_drop(line, i, prev, next) ++ clause_drop(line, i, counts) ++ guard_drop(line, i)
    end)
    |> Enum.map(&Map.put(&1, :fn, enclosing_fn(arr, &1.line)))
  end

  @spec apply_edit(String.t(), candidate()) :: String.t()
  def apply_edit(text, %{line: i, old: old, new: new}) do
    lines = String.split(text, "\n")
    ^old = Enum.at(lines, i)

    lines
    |> then(fn ls ->
      if is_nil(new), do: List.delete_at(ls, i), else: List.replace_at(ls, i, new)
    end)
    |> Enum.join("\n")
  end

  @spec twin(String.t(), candidate(), non_neg_integer()) :: String.t()
  def twin(text, %{line: i}, k) do
    lines = String.split(text, "\n")
    j = head_above(lines, i)
    indent = Regex.run(~r/^\s*/u, Enum.at(lines, j)) |> hd()
    comment = Enum.at(@twin_comments, rem(k, length(@twin_comments)))
    lines |> List.insert_at(j, indent <> comment) |> Enum.join("\n")
  end

  @spec heads(String.t()) :: [%{line: non_neg_integer(), fn: String.t()}]
  def heads(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.with_index()
    |> Enum.flat_map(fn {l, i} ->
      case Regex.run(@def_head, l) do
        [_, name] -> [%{line: i, fn: name}]
        _ -> []
      end
    end)
  end

  @spec account(String.t()) :: String.t()
  def account(rationale) when is_binary(rationale) do
    if String.contains?(rationale, "No other behaviour changes"),
      do: rationale,
      else: rationale <> @closing
  end

  @spec sample([candidate()], integer(), pos_integer(), keyword()) ::
          {[{non_neg_integer(), candidate()}], term()}
  def sample(cands, seed, per, opts \\ [])
      when is_list(cands) and is_integer(seed) and is_integer(per) and per > 0 do
    {fun, state} = Keyword.get(opts, :shuffle, {&shuffle/2, seed_state(seed)})
    groups = cands |> Enum.group_by(& &1.op) |> Enum.sort_by(&elem(&1, 0))

    Enum.flat_map_reduce(groups, state, fn {_op, cs}, st ->
      {shuffled, st} = fun.(cs, st)
      {shuffled |> Enum.take(per) |> Enum.with_index() |> Enum.map(fn {c, k} -> {k, c} end), st}
    end)
  end

  @spec seed_state(integer()) :: :rand.state()
  def seed_state(seed) when is_integer(seed), do: :rand.seed_s(:exsss, {seed, 1129, 2413})

  @spec shuffle(list(), :rand.state()) :: {list(), :rand.state()}
  def shuffle(list, st) do
    arr = list |> Enum.with_index() |> Map.new(fn {v, i} -> {i, v} end)

    {arr, st} =
      Enum.reduce((length(list) - 1)..1//-1, {arr, st}, fn i, {a, s} ->
        {j1, s} = :rand.uniform_s(i + 1, s)
        j = j1 - 1
        {a |> Map.put(i, a[j]) |> Map.put(j, a[i]), s}
      end)

    {Enum.map(0..(length(list) - 1)//1, &arr[&1]), st}
  end

  @spec key(candidate()) :: [String.t()]
  def key(%{old: old, new: new} = c) do
    changed = if is_nil(new), do: old, else: old <> " " <> new
    stop = ~w(when is_integer is_binary is_map is_list false true state reply error Enum String)

    words = for [t] <- Regex.scan(~r/[A-Za-z_][A-Za-z0-9_]{4,}/u, changed), t not in stop, do: t
    nums = for [t] <- Regex.scan(~r/\d[\d_]{2,}/u, changed), do: t
    fun = if is_binary(c[:fn]), do: [String.replace(c.fn, ~r/[?!]+$/u, "")], else: []

    (fun ++ words ++ nums) |> Enum.uniq() |> Enum.sort()
  end

  defp code_lines(lines) do
    {out, _} =
      lines
      |> Enum.with_index()
      |> Enum.reduce({[], false}, fn {line, i}, {acc, in_doc} ->
        s = String.trim(line)

        cond do
          rem(count_of(s, ~s(""")), 2) == 1 ->
            {acc, not in_doc}

          in_doc or s == "" or String.starts_with?(s, ["#", "@moduledoc", "@doc", "@impl"]) ->
            {acc, in_doc}

          true ->
            {[{i, line} | acc], in_doc}
        end
      end)

    Enum.reverse(out)
  end

  defp count_of(s, sub), do: s |> :binary.matches(sub) |> length()

  defp swaps(line, i) do
    for {op, re, new} <- @swaps, m = first_outside(re, line), m != nil do
      {pos, len} = m
      %{op: op, line: i, old: line, new: splice(line, pos, len, new)}
    end
  end

  defp first_outside(re, line) do
    re
    |> Regex.scan(line, return: :index)
    |> Enum.map(&hd/1)
    |> Enum.find(fn {pos, _} -> not in_string_or_comment?(line, pos) end)
  end

  defp const_scale(line, i) do
    @int_literal
    |> Regex.scan(line, return: :index)
    |> Enum.find_value([], fn [_, {pos, len}] ->
      lit = binary_part(line, pos, len)
      n = lit |> String.replace("_", "") |> String.to_integer()

      if not in_string_or_comment?(line, pos) and n >= 10,
        do: [
          %{
            op: "const_scale",
            line: i,
            old: line,
            new: splice(line, pos, len, scaled(lit, n * 10))
          }
        ]
    end)
  end

  defp scaled(lit, n) do
    if String.contains?(lit, "_"), do: group(Integer.to_string(n)), else: Integer.to_string(n)
  end

  defp group(digits) do
    digits
    |> String.reverse()
    |> String.graphemes()
    |> Enum.chunk_every(3)
    |> Enum.map_join("_", &Enum.join/1)
    |> String.reverse()
  end

  defp pipe_drop(line, i, prev, next) do
    if Regex.match?(@pipe, line) and is_binary(next) and
         (Regex.match?(@pipe, next) or Regex.match?(@pipe, prev)),
       do: [%{op: "pipe_drop", line: i, old: line, new: nil}],
       else: []
  end

  defp clause_drop(line, i, counts) do
    case Regex.run(@one_line_clause, line) do
      [_, name] ->
        if Map.get(counts, name, 0) >= 2,
          do: [%{op: "clause_drop", line: i, old: line, new: nil}],
          else: []

      _ ->
        []
    end
  end

  defp guard_drop(line, i) do
    case Regex.run(@guarded_head, line) do
      [_, head] -> [%{op: "guard_drop", line: i, old: line, new: head <> " do"}]
      _ -> []
    end
  end

  defp in_string_or_comment?(line, pos) do
    before = binary_part(line, 0, pos)

    if rem(quotes(before), 2) == 1 do
      true
    else
      case :binary.match(line, " #") do
        {h, _} when h < pos -> rem(quotes(binary_part(line, 0, h)), 2) == 0
        _ -> false
      end
    end
  end

  defp quotes(s), do: @unescaped_quote |> Regex.scan(s) |> length()

  defp splice(line, pos, len, new),
    do:
      binary_part(line, 0, pos) <>
        new <> binary_part(line, pos + len, byte_size(line) - pos - len)

  defp enclosing_fn(arr, i) do
    Enum.find_value(i..0//-1, fn j ->
      case Regex.run(@def_head, elem(arr, j)) do
        [_, name] -> name
        _ -> nil
      end
    end)
  end

  defp head_above(lines, i) do
    Enum.find(i..1//-1, 0, fn j -> Regex.match?(~r/^\s*defp?\s/u, Enum.at(lines, j)) end)
  end
end
