# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jsonl do
  @moduledoc """
  Decoding helpers for JSON Lines input. Each line is parsed as JSON and counted as kept when
  it is a map that passes the :accept predicate (default is_map), as foreign when it is valid
  JSON that is not accepted, or as undecodable when parsing fails. Results are returned as a
  list of maps plus a stats map with lines, kept, undecodable, and foreign counts. Both files
  and in-memory input are supported, and undecodable lines are reported through FailSoft under
  the caller's :tag.
  - decode_lines/2 decodes a binary or a list of lines into {rows, stats}.
  - read_file/2 reads a file; the :missing option decides whether a missing file is an error
    or an empty result.
  - rows/2 reads a file and returns only the rows, recording read failures and dropped lines
    through FailSoft.
  - rows_of/2 applies the same decoding to in-memory input, using the :file option for the
    reported name.
  - empty_stats/0 returns the zeroed stats map.
  """

  alias Crane.FailSoft

  @type stats :: %{
          lines: non_neg_integer(),
          kept: non_neg_integer(),
          undecodable: non_neg_integer(),
          foreign: non_neg_integer()
        }

  @empty %{lines: 0, kept: 0, undecodable: 0, foreign: 0}

  def empty_stats, do: @empty

  @spec decode_lines(binary() | [binary()], keyword()) :: {[map()], stats()}
  def decode_lines(input, opts \\ [])

  def decode_lines(binary, opts) when is_binary(binary),
    do: decode_lines(String.split(binary, "\n", trim: true), opts)

  def decode_lines(lines, opts) when is_list(lines) do
    accept = Keyword.get(opts, :accept, &is_map/1)

    {rows, stats} =
      lines
      |> Enum.reduce({[], @empty}, fn line, {acc, st} ->
        st = %{st | lines: st.lines + 1}

        case Jason.decode(line) do
          {:ok, %{} = row} ->
            if accept.(row),
              do: {[row | acc], %{st | kept: st.kept + 1}},
              else: {acc, %{st | foreign: st.foreign + 1}}

          {:ok, _scalar_or_list} ->
            {acc, %{st | foreign: st.foreign + 1}}

          {:error, _} ->
            {acc, %{st | undecodable: st.undecodable + 1}}
        end
      end)

    {Enum.reverse(rows), stats}
  end

  @spec read_file(Path.t(), keyword()) :: {:ok, [map()], stats()} | {:error, term()}
  def read_file(path, opts \\ []) do
    case File.read(path) do
      {:ok, raw} ->
        {rows, stats} = decode_lines(raw, opts)
        {:ok, rows, stats}

      {:error, :enoent} ->
        if Keyword.get(opts, :missing, :empty) == :error,
          do: {:error, :enoent},
          else: {:ok, [], @empty}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec rows(Path.t(), keyword()) :: [map()]
  def rows(path, opts) do
    tag = Keyword.fetch!(opts, :tag)

    case read_file(path, opts) do
      {:ok, rows, stats} ->
        note_drops(tag, path, stats)
        rows

      {:error, reason} ->
        FailSoft.record(tag, {:read_failed, path, reason})
        []
    end
  end

  @spec rows_of(binary() | [binary()], keyword()) :: [map()]
  def rows_of(binary, opts) do
    tag = Keyword.fetch!(opts, :tag)
    {rows, stats} = decode_lines(binary, opts)
    note_drops(tag, Keyword.get(opts, :file, "<window>"), stats)
    rows
  end

  defp note_drops(_tag, _path, %{undecodable: 0}), do: :ok

  defp note_drops(tag, path, %{undecodable: n}),
    do: FailSoft.record(tag, {:undecodable_lines, n, Path.basename(to_string(path))})
end
