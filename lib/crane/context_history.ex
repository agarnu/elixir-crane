# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ContextHistory do
  @moduledoc """
  Stores the chunked turn history of a job as an append-only JSON Lines file, with a companion
  metadata file that tracks chunk count, seen tools, seen failure classes, and open gaps. Each
  chunk records its step range, tools, failure classes, and a structural summary built from
  its turns. Gap entries mark unanswered questions as open, and they can be resolved later.
  The storage location comes from application configuration.
  - write_chunk/3 appends a chunk of turns and updates the metadata sets.
  - write_gap_entry/3 records an open gap and reports a failure outcome to the expertise
    directory.
  - resolve_gap/2 marks an open gap as addressed.
  - search/2 filters a job's chunks by tool or failure class.
  - gap_analysis/1 lists directory tools that the job has not yet used.
  """

  require Logger

  alias Crane.ExpertiseDirectoryServer
  alias Crane.JsonSafe

  @default_base_path "/tmp/crane-context-history"

  @spec write_chunk(String.t(), [map()], String.t()) :: {:ok, String.t()} | {:error, term()}
  def write_chunk(job_id, turns, chunk_type \\ "observation")

  def write_chunk(job_id, turns, chunk_type) when is_list(turns) and turns != [] do
    base = base_path()
    File.mkdir_p!(base)

    jsonl_path = Path.join(base, "#{job_id}.jsonl")
    meta_path = Path.join(base, "#{job_id}.meta.json")

    meta = load_meta(meta_path)
    seq = meta["chunk_count"]

    chunk_id = "#{job_id}:#{seq}"
    step_range = extract_step_range(turns)
    tools = extract_tools(turns)
    failure_classes = extract_failure_classes(turns)
    summary = structural_summary(turns, tools, failure_classes)

    chunk = %{
      chunk_id: chunk_id,
      job_id: job_id,
      chunk_type: chunk_type,
      step_range: step_range,
      cut_at: DateTime.to_iso8601(DateTime.utc_now()),
      tools: tools,
      failure_classes: failure_classes,
      summary: summary,
      linked_chunks: [],
      turns: turns
    }

    line = JsonSafe.encode!(chunk) <> "\n"

    case File.write(jsonl_path, line, [:append]) do
      :ok ->
        updated_meta = %{
          "chunk_count" => seq + 1,
          "seen_tools" => Enum.uniq(meta["seen_tools"] ++ tools),
          "seen_failure_classes" => Enum.uniq(meta["seen_failure_classes"] ++ failure_classes),
          "open_gap_count" => meta["open_gap_count"] || 0
        }

        File.write(meta_path, JsonSafe.encode!(updated_meta))

        Logger.debug(
          "[ctx_hist] #{job_id} chunk #{seq} (#{chunk_type}) written (#{length(turns)} turns)"
        )

        {:ok, chunk_id}

      {:error, reason} ->
        Logger.warning(
          "[ctx_hist] #{job_id} write failed (#{reason}), skipping Layer 2 persistence"
        )

        {:ok, chunk_id}
    end
  end

  def write_chunk(_job_id, [], _chunk_type), do: {:ok, :empty}

  @spec write_gap_entry(String.t(), String.t() | nil, String.t()) ::
          {:ok, String.t()} | {:error, term()}
  def write_gap_entry(job_id, question_id, gap_reason) do
    base = base_path()
    File.mkdir_p!(base)

    jsonl_path = Path.join(base, "#{job_id}.jsonl")
    meta_path = Path.join(base, "#{job_id}.meta.json")

    meta = load_meta(meta_path)
    seq = meta["chunk_count"]

    chunk_id = "#{job_id}:#{seq}"
    now = DateTime.to_iso8601(DateTime.utc_now())

    entry = %{
      chunk_id: chunk_id,
      job_id: job_id,
      chunk_type: "gap",
      status: "open",
      addresses_question: question_id,
      gap_reason: gap_reason,
      step_range: [nil, nil],
      cut_at: now,
      tools: [],
      failure_classes: [],
      summary: "gap: #{gap_reason}",
      linked_chunks: [],
      turns: []
    }

    line = JsonSafe.encode!(entry) <> "\n"
    File.write!(jsonl_path, line, [:append])

    updated_meta = %{
      "chunk_count" => seq + 1,
      "seen_tools" => meta["seen_tools"],
      "seen_failure_classes" => meta["seen_failure_classes"],
      "open_gap_count" => (meta["open_gap_count"] || 0) + 1
    }

    File.write!(meta_path, JsonSafe.encode!(updated_meta))
    Logger.debug("[ctx_hist] #{job_id} gap entry #{chunk_id}: #{gap_reason}")
    ExpertiseDirectoryServer.record_outcome(job_id, "gap-entry", :failure)
    {:ok, chunk_id}
  end

  @spec resolve_gap(String.t(), String.t()) :: :ok | {:error, :not_found}
  def resolve_gap(job_id, chunk_id) do
    path = Path.join(base_path(), "#{job_id}.jsonl")
    unless File.exists?(path), do: throw({:error, :not_found})

    lines = path |> File.stream!() |> Enum.to_list()

    {updated, found} =
      Enum.map_reduce(lines, false, fn line, acc ->
        chunk = Jason.decode!(line)

        if chunk["chunk_id"] == chunk_id and chunk["chunk_type"] == "gap" do
          {JsonSafe.encode!(Map.put(chunk, "status", "addressed")) <> "\n", true}
        else
          {line, acc}
        end
      end)

    if found do
      File.write!(path, Enum.join(updated))
      meta_path = Path.join(base_path(), "#{job_id}.meta.json")
      meta = load_meta(meta_path)
      updated_meta = Map.update(meta, "open_gap_count", 0, &max(0, &1 - 1))
      File.write!(meta_path, JsonSafe.encode!(updated_meta))
      :ok
    else
      {:error, :not_found}
    end
  catch
    e -> e
  end

  @spec open_gaps(String.t()) :: [map()]
  def open_gaps(job_id) do
    path = Path.join(base_path(), "#{job_id}.jsonl")
    unless File.exists?(path), do: throw(:no_history)

    path
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&(&1["chunk_type"] == "gap" and &1["status"] == "open"))
  catch
    :no_history -> []
  end

  @spec search(String.t(), keyword()) :: [map()]
  def search(job_id, filters \\ []) do
    path = Path.join(base_path(), "#{job_id}.jsonl")
    unless File.exists?(path), do: throw(:no_history)

    path
    |> File.stream!()
    |> Enum.map(&Jason.decode!/1)
    |> Enum.filter(&matches_filters?(&1, filters))
  catch
    :no_history -> []
  end

  @spec gap_analysis(String.t()) :: [String.t()]
  def gap_analysis(job_id) do
    meta_path = Path.join(base_path(), "#{job_id}.meta.json")

    case load_meta(meta_path) do
      %{"seen_tools" => []} ->
        []

      %{"seen_tools" => seen} ->
        all_tools = Crane.ExpertiseDirectoryServer.list_tools()
        all_tools -- seen
    end
  end

  @spec open_gap_count(String.t()) :: non_neg_integer()
  def open_gap_count(job_id) do
    meta_path = Path.join(base_path(), "#{job_id}.meta.json")
    load_meta(meta_path)["open_gap_count"] || 0
  end

  @spec read_all_chunks(String.t()) :: [map()]
  def read_all_chunks(job_id) do
    path = Path.join(base_path(), "#{job_id}.jsonl")

    if File.exists?(path) do
      path |> File.stream!() |> Enum.map(&Jason.decode!/1)
    else
      []
    end
  end

  @spec chunk_count(String.t()) :: non_neg_integer()
  def chunk_count(job_id) do
    meta_path = Path.join(base_path(), "#{job_id}.meta.json")
    load_meta(meta_path)["chunk_count"]
  end

  defp base_path do
    Application.get_env(:crane, :context_history_path, @default_base_path)
  end

  defp load_meta(path) do
    if File.exists?(path) do
      path |> File.read!() |> Jason.decode!()
    else
      %{
        "chunk_count" => 0,
        "seen_tools" => [],
        "seen_failure_classes" => [],
        "open_gap_count" => 0
      }
    end
  end

  defp extract_step_range(turns) do
    steps = turns |> Enum.map(&get_in(&1, [:meta, :step])) |> Enum.reject(&is_nil/1)

    case steps do
      [] -> [nil, nil]
      _ -> [Enum.min(steps), Enum.max(steps)]
    end
  end

  defp extract_tools(turns) do
    turns
    |> Enum.map(&get_in(&1, [:meta, :tool_name]))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp extract_failure_classes(turns) do
    turns
    |> Enum.map(&get_in(&1, [:meta, :failure_class]))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&to_string/1)
    |> Enum.uniq()
  end

  defp structural_summary(turns, tools, failure_classes) do
    n = length(turns)
    tool_str = if tools == [], do: "no tools", else: "tools=#{Enum.join(tools, ",")}"

    fail_str =
      if failure_classes == [], do: "clean", else: "failures=#{Enum.join(failure_classes, ",")}"

    "#{n} turns; #{tool_str}; #{fail_str}"
  end

  defp matches_filters?(chunk, []), do: !is_nil(chunk)

  defp matches_filters?(chunk, [{:tool, name} | rest]) do
    name in (chunk["tools"] || []) and matches_filters?(chunk, rest)
  end

  defp matches_filters?(chunk, [{:failure_class, fc} | rest]) do
    to_string(fc) in (chunk["failure_classes"] || []) and matches_filters?(chunk, rest)
  end
end
