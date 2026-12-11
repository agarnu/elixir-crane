# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.Handbooks do
  @moduledoc """
  Read-only, jailed reader over the reference documentation corpus. It lists the files in the
  configured corpus directory and reads them in pages, returning a next_offset when more
  content remains. Every requested path is expanded and symlink-resolved and must stay inside
  the corpus root, otherwise it is refused. When the corpus directory is missing, it reports a
  not-present state, and it exposes no write action.
  - Called with no path: lists all corpus files with their byte sizes.
  - Called with a path: reads that file, or lists a topic directory.
  - offset and max_bytes control paging; max_bytes defaults to 12000 and is capped at 48000.
  - The corpus location comes from the :handbooks_path application config key.
  """

  @behaviour Crane.Tool

  @default_max_bytes 12_000
  @hard_max_bytes 48_000
  @max_symlink_depth 40

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:filesystem_read],
      note:
        "read-only, jailed reader over a curated reference corpus (default /app/handbooks); " <>
          "no write action exists on this tool"
    )
  end

  @impl true
  def describe do
    %{
      name: "handbooks",
      capabilities: ["handbook-lookup", "reference-reading", "domain-guides"],
      description:
        "The reference documentation library: a curated directory of documentation " <>
          "files. Call with NO path to list every file. Call " <>
          "with a path from that listing to read it; long files are paged — the " <>
          "result tells you the next offset if there is more. Read-only.",
      params: [
        %{
          name: "path",
          type: "string",
          required: false,
          description:
            "relative path of a documentation file from the listing " <>
              "(e.g. 'topic/00-overview.md'). OMIT to list the whole corpus.",
          default: nil
        },
        %{
          name: "offset",
          type: "integer",
          required: false,
          description:
            "byte offset to continue a paged read (from a previous result's next_offset)",
          default: 0
        },
        %{
          name: "max_bytes",
          type: "integer",
          required: false,
          description:
            "maximum bytes per read (default #{@default_max_bytes}, cap #{@hard_max_bytes})",
          default: @default_max_bytes
        }
      ]
    }
  end

  @impl true
  def execute(params) when is_map(params) do
    root = root()

    cond do
      not File.dir?(root) ->
        {:ok,
         %{
           present: false,
           hint:
             "The documentation corpus is not present in this deployment (nothing at " <>
               "#{root}). This is a deployment fact, not a parameter problem — " <>
               "retrying will not change it."
         }}

      is_binary(Map.get(params, "path")) and Map.get(params, "path") != "" ->
        read(root, Map.get(params, "path"), params)

      Map.get(params, "path") in [nil, ""] ->
        list(root)

      true ->
        {:error, :schema, "param 'path' must be a string (or omitted to list the corpus)"}
    end
  end

  def execute(_), do: {:error, :schema, "params must be a map"}

  defp handbook_paths do
    r = root()
    r |> walk() |> Enum.map(&Path.relative_to(&1, r))
  rescue
    e ->
      Crane.FailSoft.record("handbooks.handbook_paths", e)
      []
  end

  defp list(root) do
    files =
      root
      |> walk()
      |> Enum.map(fn abs ->
        %{path: Path.relative_to(abs, root), bytes: file_size(abs)}
      end)
      |> Enum.sort_by(& &1.path)

    {:ok,
     %{
       present: true,
       count: length(files),
       files: files,
       hint:
         "Call handbooks with one of these paths to read it. Files over " <>
           "#{@default_max_bytes} bytes are paged; follow next_offset."
     }}
  end

  defp walk(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        Enum.flat_map(entries, fn entry ->
          full = Path.join(dir, entry)

          cond do
            File.dir?(full) -> walk(full)
            File.regular?(full) -> [full]
            true -> []
          end
        end)

      {:error, _} ->
        []
    end
  end

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      _ -> 0
    end
  end

  defp read(root, rel_path, params) do
    offset = normalize_int(Map.get(params, "offset"), 0)

    max =
      params |> Map.get("max_bytes") |> normalize_int(@default_max_bytes) |> min(@hard_max_bytes)

    with {:ok, abs} <- jail(root, rel_path) do
      case File.stat(abs) do
        {:ok, %{type: :regular, size: size}} ->
          case File.read(abs) do
            {:ok, content} ->
              chunk = binary_part_safe(content, offset, max)
              next = offset + byte_size(chunk)

              {:ok,
               %{
                 present: true,
                 path: rel_path,
                 bytes: size,
                 offset: offset,
                 content: chunk,
                 next_offset: if(next < size, do: next, else: nil),
                 complete: next >= size
               }}

            {:error, reason} ->
              {:error, :execution, "read failed: #{reason}"}
          end

        {:ok, %{type: :directory}} ->
          files =
            abs
            |> walk()
            |> Enum.map(&%{path: Path.relative_to(&1, root), bytes: file_size(&1)})
            |> Enum.sort_by(& &1.path)

          {:ok,
           %{
             present: true,
             path: rel_path,
             directory: true,
             files: files,
             hint: "'#{rel_path}' is a topic directory — pick one of its files to read."
           }}

        {:error, :enoent} ->
          {:error, :not_found,
           Crane.Naming.message("no documentation file at '#{rel_path}'", rel_path, handbook_paths(),
             kind: :handbook
           )}

        {:error, reason} ->
          {:error, :execution, "stat failed: #{reason}"}
      end
    end
  end

  defp jail(root, rel_path) do
    expanded_root = Path.expand(root)
    resolved = Path.expand(rel_path, expanded_root)

    if resolved == expanded_root or String.starts_with?(resolved, expanded_root <> "/") do
      real_root = real_path(expanded_root, @max_symlink_depth)
      real_target = real_path(resolved, @max_symlink_depth)

      if real_target == real_root or String.starts_with?(real_target, real_root <> "/") do
        {:ok, resolved}
      else
        {:error, :schema,
         "path '#{rel_path}' is a symlink (or passes through one) that resolves outside " <>
           "the documentation corpus — refused."}
      end
    else
      {:error, :schema,
       "path '#{rel_path}' resolves outside the documentation corpus — use a relative " <>
         "path from the listing (no absolute paths, no '..')."}
    end
  end

  defp real_path(path, 0), do: path

  defp real_path(path, depth) do
    case :file.read_link(path) do
      {:ok, target} ->
        target = to_string(target)

        target_abs =
          if Path.type(target) == :absolute,
            do: target,
            else: Path.expand(target, Path.dirname(path))

        real_path(target_abs, depth - 1)

      {:error, _} ->
        parent = Path.dirname(path)

        if parent == path do
          path
        else
          Path.join(real_path(parent, depth - 1), Path.basename(path))
        end
    end
  end

  defp binary_part_safe(content, offset, max) do
    size = byte_size(content)

    cond do
      offset >= size -> ""
      true -> binary_part(content, offset, min(max, size - offset))
    end
  end

  defp normalize_int(v, _default) when is_integer(v) and v >= 0, do: v

  defp normalize_int(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {n, ""} when n >= 0 -> n
      _ -> default
    end
  end

  defp normalize_int(_, default), do: default

  defp root do
    Application.get_env(:crane, :handbooks_path, "/app/handbooks")
  end
end
