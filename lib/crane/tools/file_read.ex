# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.FileRead do
  @moduledoc """
  Implements the file_read tool, which reads a text file, reads a line window from a larger
  text file, or lists a directory with entry names, sizes, and dates. Paths must be absolute
  and are checked against a deny list of secret, environment, and system locations, plus a
  configurable auditor store root, before any access. Denied directory entries are counted but
  not shown. Binary files are refused with a hint about which tool to use, and oversized files
  require a line window or byte limit. When a path is absent from disk, the tool can serve the
  matching embedded release source. The manifest declares filesystem read reach and
  concurrency by width.
  - execute/1 reads, windows, or lists the given path
  - denied_path?/1 applies the deny rules to a path
  - describe/0 returns the tool's parameters and capabilities
  - manifest/0 declares concurrency and reach
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      concurrency: :width,
      reach: [:filesystem_read],
      note:
        "the secrets/system carve-out lives in @denied_path_patterns here, not in any channel policy"
    )
  end

  @max_bytes 1_048_576
  @max_entries 100
  @entries_ceiling 1000
  @denied_path_patterns [
    ~r{^/proc(/|$)},
    ~r{/secret}i,
    ~r{(^|/)\.env(\.|$)},
    ~r{^/run/broker(/|$)},
    ~r{/priv/auditor(/|$)},
    ~r{^/data/auditor(/|$)}
  ]
  @doc false
  def denied_path?(path) do
    canonical = Crane.Permissions.Workspace.canonical(path)

    Enum.any?([path, canonical], fn p ->
      Enum.any?(@denied_path_patterns, &Regex.match?(&1, p)) or auditor_store?(p)
    end)
  end

  defp auditor_store?(path) do
    root = Application.get_env(:crane, :auditor_path, "/data/auditor")
    is_binary(root) and root != "" and (path == root or String.starts_with?(path, root <> "/"))
  end

  @impl true
  def describe do
    %{
      name: "file_read",
      capabilities: ["file-reading", "filesystem-access", "data-ingestion", "directory-listing"],
      description:
        "Read a TEXT file's contents, or list a directory's entries " <>
          "(name, size, date) when the path is a directory. A binary file (an image, " <>
          "an archive) is refused, naming the tool to use instead.",
      params: [
        %{
          name: "path",
          type: "string",
          required: true,
          description: "absolute path to the file or directory",
          default: nil
        },
        %{
          name: "max_bytes",
          type: "integer",
          required: false,
          description: "maximum bytes to read (default 1MB)",
          default: @max_bytes
        }
      ]
    }
  end

  @impl true
  def execute(%{"path" => path} = params) when is_binary(path) do
    max = params |> Map.get("max_bytes", @max_bytes) |> to_int(@max_bytes) |> max(1)

    cond do
      path == "" ->
        {:error, :schema, "path cannot be empty"}

      not String.starts_with?(path, "/") ->
        {:error, :schema, "path must be absolute (start with /)"}

      denied_path?(path) ->
        {:error, :schema, "path denied: matches a secrets/system carve-out"}

      true ->
        case File.stat(path) do
          {:ok, %{type: :regular, size: size}} when size > max ->
            case known_binary_head(path) do
              {:ok, head} -> {:error, :schema, binary_refusal(path, head, size)}
              :error -> oversized_text(path, params, size, max)
            end

          {:ok, %{type: :regular, size: size}}
          when is_map_key(params, "from_line") or is_map_key(params, "lines") ->
            case known_binary_head(path) do
              {:ok, head} -> {:error, :schema, binary_refusal(path, head, size)}
              :error -> read_window(path, params, size, max)
            end

          {:ok, %{type: :regular}} ->
            case File.read(path) do
              {:ok, content} ->
                if String.valid?(content) do
                  {:ok, %{path: path, size: byte_size(content), content: content}}
                else
                  {:error, :schema, binary_refusal(path, content, byte_size(content))}
                end

              {:error, reason} ->
                {:error, :execution, "read failed: #{reason}"}
            end

          {:ok, %{type: :directory}} ->
            list_directory(
              path,
              Map.get(params, "max_entries", @max_entries),
              Map.get(params, "match")
            )

          {:ok, %{type: type}} ->
            {:error, :schema, "path is #{type}, not a regular file"}

          {:error, :enoent} ->
            embedded_source(path, params, max)

          {:error, :eacces} ->
            {:error, :execution, "permission denied: #{path}"}

          {:error, reason} ->
            {:error, :execution, "stat failed: #{reason}"}
        end
    end
  end

  def execute(_), do: {:error, :schema, "missing required param 'path' (string)"}

  @window_chunk 65_536

  defp oversized_text(path, params, size, max) do
    cond do
      is_map_key(params, "from_line") or is_map_key(params, "lines") ->
        read_window(path, params, size, max)

      is_map_key(params, "max_bytes") ->
        read_window(path, params, size, max)

      true ->
        {:error, :execution,
         "file too large (#{size} bytes, limit #{max}): pass from_line and lines for a part of it " <>
           "(e.g. from_line: 1, lines: 200), or max_bytes for just its first bytes"}
    end
  end

  defp read_window(path, params, size, max) do
    from = params |> Map.get("from_line", 1) |> to_int(1) |> max(1)

    count =
      case Map.get(params, "lines") do
        nil -> :all
        v -> v |> to_int(1) |> max(1)
      end

    init = %{line: 1, taken: [], n: 0, bytes: 0, carry: "", stop: nil}

    acc =
      path
      |> File.stream!(@window_chunk)
      |> Enum.reduce_while(init, fn chunk, acc ->
        acc = window_feed(acc, chunk, from, count, max)
        if acc.stop, do: {:halt, acc}, else: {:cont, acc}
      end)

    acc =
      cond do
        acc.stop ->
          acc

        acc.carry != "" ->
          %{window_take(acc, acc.carry, from, count, max) | carry: ""} |> window_eof()

        true ->
          window_eof(acc)
      end

    lines = Enum.reverse(acc.taken)
    body = Enum.join(lines, "\n")
    to = from + acc.n - 1

    cond do
      lines == [] ->
        {:error, :schema, "from_line #{from} is past the end of #{path} (#{acc.line - 1} lines)"}

      not String.valid?(body) ->
        {:error, :schema, binary_refusal(path, body, size)}

      String.contains?(body, <<0>>) ->
        {:error, :schema,
         "#{path} is not a text file: the part read contains NUL bytes (first bytes: " <>
           "#{hex_preview(body)}), #{size} bytes in all. file_read returns text only. #{generic_remedy()}"}

      true ->
        eof? = acc.stop == :eof
        whole? = from == 1 and eof?

        head =
          case acc.stop do
            :line_cut ->
              "# #{path}: line #{from} is longer than the limit; showing its first #{byte_size(body)} bytes " <>
                "(the file is #{size} bytes). Pass a larger max_bytes for more of the line."

            _ ->
              "# #{path}: lines #{from}-#{to}" <>
                if(eof?, do: " (to the end of the file)", else: ", the file continues") <>
                "; #{byte_size(body)} of #{size} bytes. Pass from_line and lines to move the window."
          end

        {:ok,
         %{
           path: path,
           size: size,
           content: head <> "\n" <> body,
           truncated: not whole?,
           from_line: from,
           to_line: to,
           eof: eof?
         }}
    end
  rescue
    e -> {:error, :execution, "read failed: #{Exception.message(e)}"}
  end

  defp window_eof(%{stop: nil} = acc), do: %{acc | stop: :eof}
  defp window_eof(acc), do: acc

  defp window_feed(acc, chunk, from, count, max) do
    case :binary.split(chunk, "\n", [:global]) do
      [only] ->
        carry_more(acc, only, from, max)

      [first | rest] ->
        {middle, [last]} = Enum.split(rest, -1)

        acc =
          Enum.reduce_while([acc.carry <> first | middle], %{acc | carry: ""}, fn line, a ->
            a = window_take(a, line, from, count, max)
            if a.stop, do: {:halt, a}, else: {:cont, a}
          end)

        if acc.stop, do: acc, else: carry_more(acc, last, from, max)
    end
  end

  defp carry_more(acc, piece, from, max) do
    cond do
      acc.line < from ->
        %{acc | carry: ""}

      byte_size(acc.carry) + byte_size(piece) > max and acc.taken == [] ->
        %{acc | taken: [utf8_prefix(acc.carry <> piece, max)], n: 1, stop: :line_cut, carry: ""}

      byte_size(acc.carry) + byte_size(piece) + acc.bytes > max ->
        %{acc | stop: :bytes, carry: ""}

      true ->
        %{acc | carry: acc.carry <> piece}
    end
  end

  defp window_take(acc, line, from, count, max) do
    cost = byte_size(line) + 1

    cond do
      acc.line < from ->
        %{acc | line: acc.line + 1}

      acc.taken == [] and byte_size(line) > max ->
        %{acc | taken: [utf8_prefix(line, max)], n: 1, stop: :line_cut}

      acc.taken != [] and acc.bytes + cost > max ->
        %{acc | stop: :bytes}

      true ->
        acc = %{
          acc
          | taken: [line | acc.taken],
            n: acc.n + 1,
            bytes: acc.bytes + cost,
            line: acc.line + 1
        }

        if count != :all and acc.n >= count, do: %{acc | stop: :count}, else: acc
    end
  end

  defp utf8_prefix(bin, n) when byte_size(bin) <= n, do: bin

  defp utf8_prefix(bin, n) do
    cut = binary_part(bin, 0, n)

    Enum.find_value(0..3, cut, fn k ->
      c = binary_part(cut, 0, max(n - k, 0))
      if String.valid?(c), do: c
    end)
  end

  defp embedded_source(path, params, max) do
    case Crane.SourceIndex.indexed_path(path) do
      nil ->
        {:error, :not_found, Crane.Tool.PathResolution.message("file not found: #{path}", path)}

      rel ->
        {:ok, %{lines: n, text: text}} = Crane.SourceIndex.file(rel)
        from = params |> Map.get("from_line", 1) |> to_int(1) |> max(1)
        count = params |> Map.get("lines", n) |> to_int(n) |> max(1)
        all = String.split(text, "\n")
        window = all |> Enum.drop(from - 1) |> Enum.take(count)
        to = min(from + count - 1, n)

        head =
          if from == 1 and to >= n do
            "# #{rel}: #{n} lines, whole (embedded release source; the file is not on disk here). " <>
              "To read a part, pass from_line and lines (e.g. from_line: 750, lines: 60)."
          else
            "# #{rel}: lines #{from}-#{to} of #{n} (embedded release source; the file is not on disk here). " <>
              "Pass from_line and lines to move the window."
          end

        content = head <> "\n" <> Enum.join(window, "\n")

        if byte_size(content) > max do
          {:error, :execution,
           "file too large (#{byte_size(content)} bytes, limit #{max}): pass from_line and lines for a window"}
        else
          {:ok,
           %{
             path: path,
             size: byte_size(content),
             content: content,
             source: "embedded release source #{rel}"
           }}
        end
    end
  rescue
    _ -> {:error, :not_found, "file not found: #{path}"}
  end

  defp to_int(v, _default) when is_integer(v), do: v

  defp to_int(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {i, ""} -> i
      _ -> default
    end
  end

  defp to_int(_, default), do: default

  defp binary_refusal(path, content, size) do
    {kind, remedy} = classify_binary(content)

    "#{path} is not a text file: #{kind}, #{size} bytes, " <>
      "not valid UTF-8 (first bytes: #{hex_preview(content)}). file_read " <>
      "returns text only. #{remedy} Refusing rather than returning raw " <>
      "bytes: they are not representable in this job's context and reading " <>
      "them can destabilize the runtime."
  end

  defp classify_binary(<<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, _::binary>>),
    do: {"a PNG image", image_remedy()}

  defp classify_binary(<<0xFF, 0xD8, 0xFF, _::binary>>), do: {"a JPEG image", image_remedy()}
  defp classify_binary(<<"GIF8", _::binary>>), do: {"a GIF image", image_remedy()}

  defp classify_binary(<<"RIFF", _::binary-size(4), "WEBP", _::binary>>),
    do: {"a WebP image", image_remedy()}

  defp classify_binary(<<"%PDF-", _::binary>>), do: {"a PDF document", generic_remedy()}
  defp classify_binary(<<0x1F, 0x8B, _::binary>>), do: {"a gzip archive", generic_remedy()}
  defp classify_binary(<<"PK", 0x03, 0x04, _::binary>>), do: {"a zip archive", generic_remedy()}
  defp classify_binary(<<0x7F, "ELF", _::binary>>), do: {"an ELF executable", generic_remedy()}
  defp classify_binary(_), do: {"binary or non-UTF8-encoded data", generic_remedy()}

  defp known_binary_head(path) do
    with [head] <- path |> File.stream!(16) |> Enum.take(1),
         {kind, _} when kind != "binary or non-UTF8-encoded data" <- classify_binary(head) do
      {:ok, head}
    else
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp image_remedy,
    do:
      "To deliver the image, pass the path to send_media; it does not need the bytes here."

  defp generic_remedy,
    do:
      "There is no tool here that reads this format as text. Do not retry file_read " <>
        "on this path — the answer will be identical."

  defp hex_preview(content) do
    content
    |> binary_part(0, min(byte_size(content), 8))
    |> :binary.bin_to_list()
    |> Enum.map_join(" ", &String.pad_leading(Integer.to_string(&1, 16), 2, "0"))
  end

  defp list_directory(path, max_entries, match) do
    limit = clamp_entries(max_entries)

    case File.ls(path) do
      {:ok, names} when is_binary(match) and match != "" ->
        matched_listing(path, names, match, limit)

      {:ok, names} ->
        {denied, visible} = Enum.split_with(names, &denied_path?(Path.join(path, &1)))
        visible = Enum.sort_by(visible, &String.downcase/1)
        shown = Enum.take(visible, limit)
        truncated? = length(visible) > length(shown)

        result = %{
          path: path,
          type: "directory",
          entry_count: length(visible),
          truncated: truncated?,
          denied_entries: length(denied),
          entries: Enum.map(shown, &describe_entry(path, &1))
        }

        if truncated? do
          {:ok,
           Map.put(
             result,
             :note,
             "showing #{length(shown)} of #{length(visible)}; pass max_entries for more, or match " <>
               "with part of a name (a substring such as an image id, or /regex/) to list only those"
           )}
        else
          {:ok, result}
        end

      {:error, :eacces} ->
        {:error, :execution, "permission denied: #{path}"}

      {:error, reason} ->
        {:error, :execution, "list failed: #{reason}"}
    end
  end

  defp clamp_entries(n) when is_integer(n) and n > 0, do: min(n, @entries_ceiling)
  defp clamp_entries(_), do: @max_entries

  defp matched_listing(path, names, match, limit) do
    visible = Enum.reject(names, &denied_path?(Path.join(path, &1)))
    denied = length(names) - length(visible)

    case Crane.Tool.PathResolution.match(match, Enum.sort_by(visible, &String.downcase/1)) do
      {:error, message} ->
        {:error, :schema, message}

      {how, hits} ->
        shown = Enum.take(hits, limit)

        note =
          case {how, hits} do
            {:words, []} ->
              "no entry name contains #{inspect(match)} or shares a word with it"

            {:words, _} ->
              "no entry name contains #{inspect(match)}; these share the most words with it"

            _ when length(hits) > length(shown) ->
              "showing #{length(shown)} of #{length(hits)} matches; pass max_entries for more"

            _ ->
              nil
          end

        result = %{
          path: path,
          type: "directory",
          entry_count: length(visible),
          match: match,
          matched: if(how == :words, do: 0, else: length(hits)),
          truncated: length(hits) > length(shown),
          denied_entries: denied,
          entries: Enum.map(shown, &describe_entry(path, &1))
        }

        {:ok, if(note, do: Map.put(result, :note, note), else: result)}
    end
  end

  defp describe_entry(dir, name) do
    case File.stat(Path.join(dir, name), time: :universal) do
      {:ok, %{type: :directory}} ->
        name <> "/"

      {:ok, %{type: :regular, size: size, mtime: mtime}} ->
        "#{name}  #{human_size(size)}  #{date_string(mtime)}"

      {:ok, %{type: type}} ->
        "#{name}  (#{type})"

      {:error, reason} ->
        "#{name}  (unreadable: #{reason})"
    end
  end

  defp human_size(bytes) when bytes >= 1_073_741_824,
    do: "#{Float.round(bytes / 1_073_741_824, 1)}G"

  defp human_size(bytes) when bytes >= 1_048_576, do: "#{Float.round(bytes / 1_048_576, 1)}M"
  defp human_size(bytes) when bytes >= 1024, do: "#{Float.round(bytes / 1024, 1)}K"
  defp human_size(bytes), do: "#{bytes}B"

  defp date_string({{y, m, d}, _time}) do
    :io_lib.format("~4..0B-~2..0B-~2..0B", [y, m, d]) |> IO.iodata_to_binary()
  end

  defp date_string(_), do: "?"
end
