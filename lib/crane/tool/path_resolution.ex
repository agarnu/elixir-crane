# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tool.PathResolution do
  @moduledoc """
  Builds the short explanation a tool error carries when a path does not exist or is not the
  directory it was expected to be. It walks up from the path to the deepest existing
  directory, then lists that directory's visible entries, or when there are too many, suggests
  the names closest to the missing part and explains how to search the listing. It also
  matches a query against directory entries by substring or regex, and ranks names by lexical
  similarity. Entries the file read tool denies are never listed or counted. Rescued failures
  are recorded and produce an empty result instead of raising.
  - hint/3 builds the error suffix for a path, clipped to the prompt error budget
  - deepest_existing/1 returns the nearest existing ancestor and the missing remainder
  - entries/1 lists a directory with denied paths removed and subdirectories suffixed with /
  - match/2 filters names by substring or /regex/ and falls back to nearest names
  - nearest/3 ranks names by lexical similarity to a query
  """

  alias Crane.Discovery.Lexical

  @max_inline_entries 60
  @nearest_shown 5
  @frame_reserve 40

  @marker_re ~r/nearest existing directory: `([^`]+)`/

  @spec message(String.t(), String.t(), keyword()) :: String.t()
  def message(prefix, path, opts \\ []) when is_binary(prefix) and is_binary(path),
    do: prefix <> hint(path, String.length(prefix), opts)

  @spec hint(String.t(), non_neg_integer(), keyword()) :: String.t()
  def hint(path, prefix_length, opts \\ []) when is_binary(path) do
    path = trim(path)

    {dir, missing, head} =
      if Keyword.get(opts, :expect) == :directory and File.regular?(path) do
        dir = Path.dirname(path)

        {dir, nil,
         " — " <>
           Keyword.get(opts, :file_note, "it is a file, not a directory") <>
           "; its directory: `#{dir}`."}
      else
        {dir, missing} = deepest_existing(path)

        {dir, missing,
         " — nearest existing directory: `#{dir}`; below it, `#{missing}` does not exist."}
      end

    room =
      Crane.LlmPrompt.error_clip() - @frame_reserve - prefix_length - String.length(head)

    head <> listing_text(dir, missing, room)
  rescue
    e ->
      Crane.FailSoft.record("path_resolution.hint", e)
      ""
  end

  @spec ancestor(term()) :: String.t() | nil
  def ancestor(error) when is_binary(error) do
    case Regex.run(@marker_re, error) do
      [_, dir] -> dir
      _ -> nil
    end
  end

  def ancestor(_), do: nil

  @spec deepest_existing(String.t()) :: {String.t(), String.t()}
  def deepest_existing(path) do
    path = trim(path)
    dir = walk_up(Path.dirname(path))
    missing = path |> Path.relative_to(dir) |> String.trim_leading("/")
    {dir, if(missing == "", do: Path.basename(path), else: missing)}
  end

  defp walk_up("/"), do: "/"

  defp walk_up(dir) do
    if File.dir?(dir), do: dir, else: walk_up(Path.dirname(dir))
  end

  @spec entries(String.t()) :: {:ok, [String.t()]} | {:error, term()}
  def entries(dir) do
    if Crane.Tools.FileRead.denied_path?(dir) do
      {:error, :denied}
    else
      case File.ls(dir) do
        {:ok, names} ->
          {:ok,
           names
           |> Enum.reject(&Crane.Tools.FileRead.denied_path?(Path.join(dir, &1)))
           |> Enum.sort_by(&String.downcase/1)
           |> Enum.map(&if(File.dir?(Path.join(dir, &1)), do: &1 <> "/", else: &1))}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec match(String.t(), [String.t()]) ::
          {:regex | :substring | :words, [String.t()]} | {:error, String.t()}
  def match(query, names) when is_binary(query) and is_list(names) do
    case regex(query) do
      {:ok, re} ->
        {:regex, Enum.filter(names, &Regex.match?(re, &1))}

      {:error, msg} ->
        {:error, msg}

      :not_regex ->
        q = String.downcase(query)

        case Enum.filter(names, &String.contains?(String.downcase(&1), q)) do
          [] -> {:words, nearest(query, names, 20)}
          hits -> {:substring, hits}
        end
    end
  end

  defp regex("/" <> rest) when byte_size(rest) > 1 do
    if String.ends_with?(rest, "/") do
      case Regex.compile(String.slice(rest, 0..-2//1), "i") do
        {:ok, re} ->
          {:ok, re}

        {:error, {why, at}} ->
          {:error, "match #{inspect("/" <> rest)} is not a valid regex (#{why} at #{at})"}
      end
    else
      :not_regex
    end
  end

  defp regex(_), do: :not_regex

  @spec nearest(String.t(), [String.t()], pos_integer()) :: [String.t()]
  def nearest(query, names, n) do
    named = Enum.map(names, &{&1, MapSet.new(Lexical.tokens(spaced(&1)))})
    common = max(1, div(length(names), 2))

    words =
      query
      |> spaced()
      |> String.split()
      |> Enum.filter(fn word ->
        case Lexical.tokens(word) do
          [] -> false
          stems -> Enum.any?(stems, &(df(named, &1) in 1..common))
        end
      end)

    if words == [] do
      []
    else
      docs =
        Enum.map(
          names,
          &%{id: &1, name: &1, capabilities: [], tags: [], description: "", params: []}
        )

      words
      |> Enum.join(" ")
      |> Lexical.rank(docs)
      |> Enum.take(n)
      |> Enum.map(& &1.entry.name)
    end
  rescue
    e ->
      Crane.FailSoft.record("path_resolution.nearest", e)
      []
  end

  defp df(named, stem), do: Enum.count(named, fn {_, toks} -> MapSet.member?(toks, stem) end)

  defp spaced(text), do: String.replace(text, ["/", "_", "-", "."], " ")

  def max_inline_entries, do: @max_inline_entries

  defp listing_text(dir, missing, budget) do
    case entries(dir) do
      {:error, :denied} ->
        " It cannot be listed here."

      {:error, reason} ->
        " It could not be listed (#{inspect(reason)})."

      {:ok, []} ->
        " It is empty."

      {:ok, names} ->
        inline = " It holds #{entries_word(length(names))}: " <> Enum.join(names, ", ") <> "."

        if length(names) <= @max_inline_entries and String.length(inline) <= budget do
          inline
        else
          too_big(dir, missing, names)
        end
    end
  end

  defp too_big(dir, missing, names) do
    near =
      case missing && nearest(missing, names, @nearest_shown) do
        nil -> ""
        [] -> ""
        hits -> " Closest to `#{missing}` by name: " <> Enum.join(hits, ", ") <> "."
      end

    " It holds #{entries_word(length(names))}, too many to list here." <>
      near <>
      " To find one by part of its name (an id, a date, a word), call file_read with " <>
      "path #{inspect(dir)} and match \"<that part>\" — a substring, or /regex/."
  end

  defp entries_word(1), do: "1 entry"
  defp entries_word(n), do: "#{n} entries"

  defp trim("/"), do: "/"
  defp trim(path), do: String.trim_trailing(path, "/")
end
