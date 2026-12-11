# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SourceIndex.Builder do
  @moduledoc """
  Splits Elixir source files into line-numbered chunks for indexing. build_chunks/2 walks a
  list of files and returns chunks with paths relative to a root, and chunk_source/2 cuts one
  file at top-level definition boundaries, attaching leading comments and attributes to the
  definition that follows them. Each chunk records its module name, line range, text, and
  identifiers, both from the full text and from code with doc strings and comment lines
  removed. Definitions longer than 80 lines are split into pieces of at most 80 lines.
  - build_chunks/2: chunk every file in a list against a root directory
  - chunk_source/2: split one source string into chunk maps
  - strip_prose/1: remove @doc and @moduledoc content and comment lines
  - chunk_idents/1: extract identifier, atom, and dotted module names
  """

  @max_chunk_lines 80

  @boundary_re ~r/^\s*(?:def|defp|defmacro|defmacrop|defmodule|defstruct|defguardp?|@[a-z_]+\s)/
  @attach_re ~r/^\s*(?:#|@spec\b|@doc\b|@impl\b)/
  @skip_boundary_re ~r/^\s*@(?:spec|doc|impl)\b/
  @defmodule_re ~r/^\s*defmodule\s+([A-Z][\w.]*)/

  @tok_re ~r/[A-Za-z_][A-Za-z0-9_?!]*/
  @atom_re ~r/(?<![\w:.])(:[a-z_][A-Za-z0-9_?!]*)/
  @mod_re ~r/[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)+/

  @spec build_chunks([String.t()], String.t()) :: [map()]
  def build_chunks(files, root) do
    Enum.flat_map(files, fn path -> chunk_file(path, Path.relative_to(path, root)) end)
  end

  @doc false
  def chunk_file(path, rel) do
    chunk_source(File.read!(path), rel)
  end

  @spec chunk_source(String.t(), String.t()) :: [map()]
  def chunk_source(source, rel) do
    lines = String.split(source, "\n")

    mod =
      Enum.find_value(lines, fn l ->
        case Regex.run(@defmodule_re, l) do
          [_, m] -> m
          _ -> nil
        end
      end)

    starts =
      lines
      |> Enum.with_index()
      |> Enum.flat_map(fn {l, i} ->
        if Regex.match?(@boundary_re, l) and not Regex.match?(@skip_boundary_re, l),
          do: [attach_start(lines, i)],
          else: []
      end)
      |> Enum.uniq()
      |> Enum.sort()

    starts = if starts == [] or hd(starts) != 0, do: [0 | starts], else: starts
    ends = tl(starts) ++ [length(lines)]

    Enum.zip(starts, ends)
    |> Enum.flat_map(fn {a, b} ->
      lines
      |> Enum.slice(a, b - a)
      |> Enum.chunk_every(@max_chunk_lines)
      |> Enum.with_index()
      |> Enum.flat_map(fn {piece, n} ->
        text = Enum.join(piece, "\n")

        if String.trim(text) == "" do
          []
        else
          l1 = a + n * @max_chunk_lines + 1

          [
            %{
              path: rel,
              mod: mod,
              l1: l1,
              l2: l1 + length(piece) - 1,
              text: text,
              idents: chunk_idents(text),
              code_idents: text |> strip_prose() |> chunk_idents()
            }
          ]
        end
      end)
    end)
  end

  defp attach_start(_lines, 0), do: 0

  defp attach_start(lines, i) do
    Enum.reduce_while((i - 1)..0//-1, i, fn j, acc ->
      if Regex.match?(@attach_re, Enum.at(lines, j)), do: {:cont, j}, else: {:halt, acc}
    end)
  end

  @spec strip_prose(String.t()) :: String.t()
  def strip_prose(src) do
    src
    |> String.replace(~r/@(?:module)?doc\s+~?S?"""[\s\S]*?"""/, " ")
    |> String.replace(~r/@(?:module)?doc\s+"[^"\n]*"/, " ")
    |> String.replace(~r/@(?:module)?doc\s+false/, " ")
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
    |> Enum.join("\n")
  end

  @spec chunk_idents(String.t()) :: [String.t()]
  def chunk_idents(text) do
    toks = @tok_re |> Regex.scan(text) |> Enum.map(&hd/1)
    atoms = @atom_re |> Regex.scan(text) |> Enum.map(&Enum.at(&1, 1))
    mods = @mod_re |> Regex.scan(text) |> Enum.map(&hd/1)
    (toks ++ atoms ++ mods) |> Enum.uniq()
  end
end
