# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.SourceRead do
  @moduledoc """
  Implements the source_read tool, which lets an agent read crane's own running source tree. A
  relative path is checked with Crane.Code.Source, which defines the in-scope roots (lib/,
  config/, priv/, test/, mix.exs, mix.lock). A directory path returns a file listing, and a
  file path returns a line window chosen by from_line and lines. Out-of-scope paths are
  rejected with a schema error, and paths with no matching source file return a not-found
  error. Output is capped at 60,000 bytes and directory listings at 400 entries.
  - execute/1 reads a file window or lists a directory for the given path
  - manifest/0 declares the tool's reach and note
  - describe/0 gives the tool's name, capabilities, and parameter schema
  """
  @behaviour Crane.Tool

  alias Crane.Code.Source

  @max_bytes 60_000
  @max_listing 400

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:source_read],
      note:
        "reads crane's own source tree only (toolchain src/ or the embedded lib/); no other path resolves"
    )
  end

  @impl true
  def describe do
    %{
      name: "source_read",
      capabilities: ["source-read", "self-inspection", "code-reading"],
      description:
        "Read crane's own source code (the running build's): a file under lib/, config/, priv/ or test/, or " <>
          "mix.exs / mix.lock. Pass a relative path like 'lib/crane/tools/event_stats.ex'; from_line and lines " <>
          "select a window. A directory path (e.g. 'lib/crane/code') lists its files.",
      params: [
        %{
          name: "path",
          type: "string",
          required: true,
          description: "relative path, e.g. lib/crane/governance/code_proposal.ex",
          default: nil
        },
        %{
          name: "from_line",
          type: "integer",
          required: false,
          description: "first line (1-based)",
          default: 1
        },
        %{
          name: "lines",
          type: "integer",
          required: false,
          description: "how many lines",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"path" => path} = params) when is_binary(path) do
    rel = path |> String.trim() |> String.trim_leading("/") |> String.trim_trailing("/")

    if Source.in_scope?(rel) do
      case Source.list(rel) do
        {:ok, files} -> list(rel, files)
        :error -> read(rel, params)
      end
    else
      {:error, :schema,
       "source_read reads only lib/, config/, priv/, test/, mix.exs, mix.lock (relative paths, no '..'); got #{inspect(path)}"}
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'path' (string)"}

  @doc false
  def in_scope?(rel), do: Source.in_scope?(rel)

  defp list(rel, files) do
    shown = Enum.take(files, @max_listing)

    more =
      if length(files) > @max_listing,
        do: " (first #{@max_listing} of #{length(files)})",
        else: ""

    {:ok,
     %{
       path: rel,
       files: shown,
       content: "# #{rel}/: #{length(files)} files#{more}\n" <> Enum.join(shown, "\n")
     }}
  end

  defp read(rel, params) do
    case Source.text(rel) do
      {:ok, text, source} -> window(rel, text, source, params)
      :error -> {:error, :not_found, "no source file #{rel} in this build"}
    end
  end

  defp window(rel, text, source, params) do
    all = String.split(text, "\n")
    n = length(all)
    from = params |> Map.get("from_line", 1) |> to_int(1) |> max(1)
    count = params |> Map.get("lines") |> to_int(n) |> max(1)
    to = min(from + count - 1, n)
    body = all |> Enum.drop(from - 1) |> Enum.take(count) |> Enum.join("\n")
    head = "# #{rel}: lines #{from}-#{to} of #{n} (#{source})"
    content = head <> "\n" <> body

    if byte_size(content) > @max_bytes,
      do:
        {:error, :execution,
         "#{rel}: #{byte_size(content)} bytes over the #{@max_bytes} limit — pass from_line and lines"},
      else: {:ok, %{path: rel, lines: n, content: content}}
  end

  defp to_int(v, _) when is_integer(v), do: v

  defp to_int(v, d) when is_binary(v),
    do:
      case(Integer.parse(v),
        do: (
          {i, _} -> i
          _ -> d
        )
      )

  defp to_int(_, d), do: d
end
