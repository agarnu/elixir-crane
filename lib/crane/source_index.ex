# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.SourceIndex do
  @moduledoc """
  Indexes the application's own Elixir source under lib/ and retrieves relevant code for a
  piece of text. At compile time it reads every lib/ .ex file except its own two files, splits
  them into chunks, and records how often each identifier appears across chunks. At runtime it
  extracts identifiers from text (module names, qualified calls, atoms, snake_case words, and
  backtick spans), scores chunks by the rarity-weighted identifiers they contain, and formats
  the best matches as a labelled source block. The index is cached in persistent terms.

  - chunk_count/0 returns how many source chunks were indexed.
  - identifiers/2 extracts identifiers from text that exist in the index.
  - specific_identifiers/2 keeps only identifiers rare enough to be informative.
  - spans/2 returns the top-scoring source chunks for a text.
  - file/1 and indexed_path/1 return indexed file text or check whether a path is indexed.
  - section/2 renders the top spans as a labelled block, or nil when nothing matches.
  """

  @lib_dir Path.expand("..", __DIR__)
  @root_dir Path.expand("../..", __DIR__)
  @own_files ["source_index.ex", "source_index/builder.ex"]
  @files @lib_dir
         |> Path.join("**/*.ex")
         |> Path.wildcard()
         |> Enum.reject(fn p ->
           Enum.any?(@own_files, &String.ends_with?(p, "lib/crane/" <> &1))
         end)
         |> Enum.sort()

  for path <- @files do
    @external_resource path
  end

  @max_df_fraction 0.02
  @min_df_cap 3
  @partial_weight 0.5
  @prose_weight 0.5

  @tok_re ~r/[A-Za-z_][A-Za-z0-9_?!]*/
  @atom_re ~r/(?<![\w:.])(:[a-z_][A-Za-z0-9_?!]*)/
  @mod_re ~r/[A-Z][A-Za-z0-9_]*(?:\.[A-Z][A-Za-z0-9_]*)+/
  @mf_re ~r/(?:[A-Z][A-Za-z0-9_]*\.)*[A-Z][A-Za-z0-9_]*\.[a-z_][A-Za-z0-9_?!]*\/\d+/
  @snake_re ~r/\b[a-z][a-z0-9]*(?:_[a-z0-9]+)+\b/
  @backtick_re ~r/`([^`]{2,60})`/
  @word_re ~r/[a-z][a-z0-9]*/

  @chunks Crane.SourceIndex.Builder.build_chunks(@files, @root_dir)
  @df @chunks |> Enum.flat_map(& &1.idents) |> Enum.frequencies()
  @blob :erlang.term_to_binary({@chunks, @df}, [:compressed])
  @chunk_count length(@chunks)

  @spec chunk_count() :: non_neg_integer()
  def chunk_count, do: @chunk_count

  @doc false
  def index do
    case :persistent_term.get({__MODULE__, :index}, nil) do
      nil ->
        {chunks, df} = :erlang.binary_to_term(@blob)

        idx = %{
          chunks:
            Enum.map(
              chunks,
              &%{&1 | idents: MapSet.new(&1.idents), code_idents: MapSet.new(&1.code_idents)}
            ),
          df: df,
          n: length(chunks)
        }

        :persistent_term.put({__MODULE__, :index}, idx)
        idx

      idx ->
        idx
    end
  end

  @spec identifiers(String.t(), keyword()) :: [String.t()]
  def identifiers(text, opts \\ []) when is_binary(text) do
    %{df: df} = index()
    normalise = Keyword.get(opts, :normalise, true)

    mf =
      @mf_re
      |> Regex.scan(text)
      |> Enum.flat_map(fn [m] ->
        [qualified, _arity] = String.split(m, "/", parts: 2)
        parts = String.split(qualified, ".")
        [List.last(parts), parts |> Enum.drop(-1) |> Enum.join(".")]
      end)

    mods = @mod_re |> Regex.scan(text) |> Enum.map(&hd/1)
    atoms = @atom_re |> Regex.scan(text) |> Enum.map(&Enum.at(&1, 1))
    snakes = @snake_re |> Regex.scan(text) |> Enum.map(&hd/1)

    ticks =
      @backtick_re
      |> Regex.scan(text)
      |> Enum.flat_map(fn [_, b] -> @tok_re |> Regex.scan(b) |> Enum.map(&hd/1) end)

    joined =
      if normalise do
        words = @word_re |> Regex.scan(String.downcase(text)) |> Enum.map(&hd/1)
        pairs = words |> Enum.chunk_every(2, 1, :discard) |> Enum.map(&Enum.join(&1, "_"))
        triples = words |> Enum.chunk_every(3, 1, :discard) |> Enum.map(&Enum.join(&1, "_"))
        pairs ++ triples
      else
        []
      end

    (mf ++ mods ++ atoms ++ snakes ++ ticks ++ joined)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.filter(&Map.has_key?(df, &1))
  end

  def identifiers(_, _), do: []

  @spec specific_identifiers(String.t(), keyword()) :: [String.t()]
  def specific_identifiers(text, opts \\ []) do
    %{df: df, n: n} = index()
    cap = max(@min_df_cap, trunc(n * @max_df_fraction))
    exclude = opts |> Keyword.get(:exclude, []) |> MapSet.new()

    text
    |> Crane.Literal.operative()
    |> identifiers(opts)
    |> Enum.reject(&MapSet.member?(exclude, &1))
    |> Enum.filter(&(Map.get(df, &1, n + 1) <= cap))
    |> Enum.sort_by(&Map.get(df, &1))
  end

  @spec spans(String.t(), keyword()) :: [map()]
  def spans(text, opts \\ []) when is_binary(text) do
    %{chunks: chunks, df: df, n: n} = index()
    k = Keyword.get(opts, :k, 3)
    specific = specific_identifiers(text, opts)
    partial? = Keyword.get(opts, :partial, true)

    if specific == [] do
      []
    else
      chunks
      |> Enum.flat_map(fn c ->
        hits = Enum.filter(specific, &MapSet.member?(c.idents, &1))

        partial =
          if partial? do
            Enum.filter(specific, fn t ->
              String.contains?(t, "_") and t not in hits and
                Enum.any?(c.idents, fn ci ->
                  ci != t and String.contains?("_" <> ci <> "_", "_" <> t <> "_")
                end)
            end)
          else
            []
          end

        weight = fn t -> if MapSet.member?(c.code_idents, t), do: 1.0, else: @prose_weight end

        score =
          Enum.reduce(hits, 0.0, &(&2 + weight.(&1) * :math.log(n / df[&1]))) +
            Enum.reduce(partial, 0.0, &(&2 + @partial_weight * :math.log(n / df[&1])))

        if score > 0.0,
          do: [
            %{
              path: c.path,
              mod: c.mod,
              l1: c.l1,
              l2: c.l2,
              text: c.text,
              score: score,
              hits: hits,
              partial: partial
            }
          ],
          else: []
      end)
      |> Enum.sort_by(fn s -> {-s.score, -(length(s.hits) + length(s.partial))} end)
      |> Enum.take(k)
    end
  end

  def spans(_, _), do: []

  @spec file(String.t()) ::
          {:ok, %{path: String.t(), lines: pos_integer(), text: String.t()}} | :error
  def file(rel) when is_binary(rel) do
    case Enum.filter(index().chunks, &(&1.path == rel)) do
      [] ->
        :error

      chunks ->
        text = chunks |> Enum.sort_by(& &1.l1) |> Enum.map_join("\n", & &1.text)
        {:ok, %{path: rel, lines: length(String.split(text, "\n")), text: text}}
    end
  end

  def file(_), do: :error

  @spec indexed_path(String.t()) :: String.t() | nil
  def indexed_path(path) when is_binary(path) do
    case Regex.run(~r{(?:^|/)(lib/.+\.exs?)$}, path) do
      [_, rel] -> if MapSet.member?(paths(), rel), do: rel, else: nil
      _ -> nil
    end
  end

  def indexed_path(_), do: nil

  defp paths do
    case :persistent_term.get({__MODULE__, :paths}, nil) do
      nil ->
        set = index().chunks |> Enum.map(& &1.path) |> MapSet.new()
        :persistent_term.put({__MODULE__, :paths}, set)
        set

      set ->
        set
    end
  end

  @spec section(String.t(), keyword()) :: String.t() | nil
  def section(text, opts \\ []) do
    case spans(text, opts) do
      [] ->
        nil

      top ->
        named =
          top
          |> Enum.flat_map(&(&1.hits ++ &1.partial))
          |> Enum.uniq()
          |> Enum.map_join(", ", &"`#{&1}`")

        head =
          if Keyword.get(opts, :preamble, true) do
            "SOURCE OF THIS SYSTEM (mechanical — read from this instance's own code at answer time because " <>
              "the question names #{named}; a question about how this system behaves is answered from these " <>
              "spans, and if they do not settle it, say so plainly instead of guessing):"
          else
            "SOURCE OF THIS SYSTEM (mechanical, from this instance's own code; the question names #{named}):"
          end

        body =
          Enum.map_join(top, "\n", fn s ->
            "--- #{s.path} L#{s.l1}-#{s.l2} (#{s.mod})\n#{s.text}"
          end)

        head <> "\n" <> body
    end
  end
end
