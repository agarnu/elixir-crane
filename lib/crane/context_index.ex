# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ContextIndex do
  @moduledoc """
  Maintains the index of context chunks, which are summaries of job turns stored with
  full-text search data and optional vector embeddings. Chunks are upserted by chunk_id, and
  typed edges are derived between them: same job, shared tool, shared failure class, and
  sequential step order. Retrieval ranks chunks by text match, optionally fused with embedding
  similarity using reciprocal rank fusion, and it supports graph neighbor lookup and counting.
  Only chunks whose valid_until is unset are considered current. Search functions log failures
  and return empty lists instead of raising.

  - ingest/1 upserts a chunk and its optional embedding
  - build_edges/1 derives edges from a stored chunk to other chunks
  - search/1 ranks by text, optionally fused with similarity
  - search_similar/1 ranks by embedding distance, optionally within one job
  - graph_neighbors/2 lists edges leaving a chunk
  """

  import Ecto.Query
  alias Crane.Repo
  require Logger

  @consolidation_version "v1"

  @spec ingest(map()) :: {:ok, String.t()} | {:error, term()}
  def ingest(%{"chunk_id" => chunk_id} = chunk) do
    with {:ok, row} <- build_row(chunk) do
      {embedding_str, row_no_embed} = Map.pop(row, :embedding)

      result =
        Repo.transaction(fn ->
          Repo.insert_all("context_chunks", [row_no_embed],
            on_conflict:
              {:replace,
               [
                 :summary,
                 :summary_tsv,
                 :turn_count,
                 :tools,
                 :failure_classes,
                 :confidence,
                 :consolidation_version,
                 :chunk_type,
                 :status,
                 :gap_reason
               ]},
            conflict_target: :chunk_id
          )

          if embedding_str do
            Repo.query!(
              "UPDATE context_chunks SET embedding = $1::text::vector WHERE chunk_id = $2",
              [embedding_str, chunk_id]
            )
          end

          chunk_id
        end)

      case result do
        {:ok, id} ->
          Logger.debug("[ctx_idx] ingested chunk #{id}")
          {:ok, id}

        {:error, reason} ->
          Logger.warning("[ctx_idx] ingest failed for #{chunk_id}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  def ingest(bad), do: {:error, {:missing_chunk_id, bad}}

  @spec build_edges(String.t()) :: :ok
  def build_edges(chunk_id) do
    case Repo.query(
           "SELECT job_id, tools, failure_classes, step_range_max FROM context_chunks WHERE chunk_id = $1",
           [chunk_id]
         ) do
      {:ok, %{rows: [[job_id, tools, failure_classes, step_max]]}} ->
        now = DateTime.utc_now()

        same_job_sql = """
        INSERT INTO chunk_edges (from_chunk_id, to_chunk_id, edge_type, label, weight, created_at)
        SELECT $1, chunk_id, 'same_job', $2, 0.5, $3
        FROM context_chunks
        WHERE job_id = $2 AND chunk_id != $1 AND valid_until IS NULL
        ON CONFLICT (from_chunk_id, to_chunk_id, edge_type, label) DO NOTHING
        """

        Repo.query!(same_job_sql, [chunk_id, job_id, now])

        Enum.each(tools, fn tool ->
          sql = """
          INSERT INTO chunk_edges (from_chunk_id, to_chunk_id, edge_type, label, weight, created_at)
          SELECT $1, chunk_id, 'shares_tool', $2, 1.0, $3
          FROM context_chunks
          WHERE $2 = ANY(tools) AND chunk_id != $1 AND valid_until IS NULL
          ON CONFLICT (from_chunk_id, to_chunk_id, edge_type, label) DO NOTHING
          """

          Repo.query!(sql, [chunk_id, tool, now])
        end)

        Enum.each(failure_classes, fn fc ->
          sql = """
          INSERT INTO chunk_edges (from_chunk_id, to_chunk_id, edge_type, label, weight, created_at)
          SELECT $1, chunk_id, 'shares_failure', $2, 1.5, $3
          FROM context_chunks
          WHERE $2 = ANY(failure_classes) AND chunk_id != $1 AND valid_until IS NULL
          ON CONFLICT (from_chunk_id, to_chunk_id, edge_type, label) DO NOTHING
          """

          Repo.query!(sql, [chunk_id, fc, now])
        end)

        if step_max do
          sql = """
          INSERT INTO chunk_edges (from_chunk_id, to_chunk_id, edge_type, label, weight, created_at)
          SELECT prev.chunk_id, $1, 'sequential', NULL, 2.0, $2
          FROM context_chunks prev
          WHERE prev.job_id = $3
            AND prev.step_range_max < $4
            AND prev.valid_until IS NULL
          ORDER BY prev.step_range_max DESC
          LIMIT 1
          ON CONFLICT (from_chunk_id, to_chunk_id, edge_type, label) DO NOTHING
          """

          Repo.query!(sql, [chunk_id, now, job_id, step_max])
        end

        :ok

      {:ok, %{rows: []}} ->
        Logger.warning("[ctx_idx] build_edges: chunk #{chunk_id} not found")
        :ok

      {:error, reason} ->
        Logger.warning("[ctx_idx] build_edges failed: #{inspect(reason)}")
        :ok
    end
  end

  @spec search_similar(keyword()) :: [map()]
  def search_similar(opts \\ []) do
    embedding = Keyword.fetch!(opts, :embedding)
    limit = Keyword.get(opts, :limit, 10)
    job_id = Keyword.get(opts, :job_id)
    vec_literal = "[#{Enum.join(embedding, ",")}]"

    job_filter = if job_id, do: "AND job_id = $2", else: ""
    params = if job_id, do: [vec_literal, job_id, limit], else: [vec_literal, limit]
    limit_pos = if job_id, do: "$3", else: "$2"

    sql = """
    SELECT chunk_id, job_id, chunk_type, summary, tools, failure_classes,
           step_range_min, step_range_max, valid_from, confidence, turn_count,
           1 - (embedding <=> $1::text::vector) AS similarity
    FROM context_chunks
    WHERE valid_until IS NULL
      AND embedding IS NOT NULL
      #{job_filter}
    ORDER BY embedding <=> $1::text::vector
    LIMIT #{limit_pos}
    """

    case Repo.query(sql, params) do
      {:ok, %{rows: rows, columns: cols}} ->
        atoms = Enum.map(cols, &String.to_atom/1)
        Enum.map(rows, fn row -> atoms |> Enum.zip(row) |> Map.new() end)

      {:error, reason} ->
        Logger.warning("[ctx_idx] search_similar failed: #{inspect(reason)}")
        []
    end
  rescue
    e ->
      Logger.warning("[ctx_idx] search_similar crashed: #{inspect(e)}")
      []
  end

  @spec search(keyword()) :: [map()]
  def search(opts \\ []) do
    text_query = Keyword.get(opts, :query)
    job_id = Keyword.get(opts, :job_id)
    tool = Keyword.get(opts, :tool)
    failure_class = Keyword.get(opts, :failure_class)
    chunk_type = Keyword.get(opts, :chunk_type)
    since = Keyword.get(opts, :since)
    mode = Keyword.get(opts, :mode, :recall)
    default_limit = if mode == :precise, do: 5, else: 20
    limit = Keyword.get(opts, :limit, default_limit)

    base =
      from(c in "context_chunks",
        where: is_nil(c.valid_until),
        select: %{
          chunk_id: c.chunk_id,
          job_id: c.job_id,
          chunk_type: c.chunk_type,
          summary: c.summary,
          tools: c.tools,
          failure_classes: c.failure_classes,
          step_range_min: c.step_range_min,
          step_range_max: c.step_range_max,
          valid_from: c.valid_from,
          confidence: c.confidence,
          turn_count: c.turn_count
        },
        limit: ^limit
      )

    lexical =
      base
      |> maybe_filter_job(job_id)
      |> maybe_filter_tool(tool)
      |> maybe_filter_failure_class(failure_class)
      |> maybe_filter_chunk_type(chunk_type)
      |> maybe_filter_since(since)
      |> maybe_rank_text(text_query)
      |> Repo.all()

    case Keyword.get(opts, :embedding) do
      nil ->
        lexical

      embedding when is_list(embedding) ->
        fuse_with_similarity(lexical, embedding, job_id, limit)
    end
  rescue
    e ->
      Logger.warning("[ctx_idx] search failed: #{inspect(e)}")
      []
  end

  @spec graph_neighbors(String.t(), String.t() | :any) :: {:ok, [map()]} | {:error, term()}
  def graph_neighbors(chunk_id, edge_type \\ :any) do
    sql =
      if edge_type == :any do
        """
        SELECT e.to_chunk_id, e.edge_type, e.label, e.weight,
               c.summary, c.job_id, c.tools
        FROM chunk_edges e
        JOIN context_chunks c ON c.chunk_id = e.to_chunk_id
        WHERE e.from_chunk_id = $1
        ORDER BY e.weight DESC
        """
      else
        """
        SELECT e.to_chunk_id, e.edge_type, e.label, e.weight,
               c.summary, c.job_id, c.tools
        FROM chunk_edges e
        JOIN context_chunks c ON c.chunk_id = e.to_chunk_id
        WHERE e.from_chunk_id = $1 AND e.edge_type = $2
        ORDER BY e.weight DESC
        """
      end

    params = if edge_type == :any, do: [chunk_id], else: [chunk_id, to_string(edge_type)]

    case Repo.query(sql, params) do
      {:ok, %{rows: rows, columns: cols}} ->
        {:ok,
         Enum.map(rows, fn row ->
           cols |> Enum.map(&String.to_atom/1) |> Enum.zip(row) |> Map.new()
         end)}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, e}
  end

  @spec count(String.t() | nil) :: non_neg_integer()
  def count(job_id \\ nil) do
    q =
      if job_id,
        do: from(c in "context_chunks", where: c.job_id == ^job_id, select: count()),
        else: from(c in "context_chunks", select: count())

    Repo.one(q) || 0
  rescue
    e ->
      Crane.FailSoft.record("context_index.count", e)
      0
  end

  defp fuse_with_similarity(lexical, embedding, job_id, limit) do
    similar = search_similar(embedding: embedding, limit: limit * 2, job_id: job_id)
    sim_by_id = Map.new(similar, &{&1.chunk_id, &1})
    lex_by_id = Map.new(lexical, &{&1.chunk_id, &1})

    Crane.Retrieval.Fusion.rrf_ranked([
      Enum.map(lexical, & &1.chunk_id),
      Enum.map(similar, & &1.chunk_id)
    ])
    |> Enum.take(limit)
    |> Enum.map(fn {id, fused} ->
      row = Map.get(lex_by_id, id) || Map.get(sim_by_id, id)
      sim = sim_by_id |> Map.get(id, %{}) |> Map.get(:similarity)
      row |> Map.put(:fused_score, fused) |> Map.put(:similarity, sim)
    end)
  end

  defp build_row(chunk) do
    now = DateTime.utc_now()

    cut_at =
      case DateTime.from_iso8601(chunk["cut_at"] || "") do
        {:ok, dt, _} -> dt
        _ -> now
      end

    embedding =
      case chunk["embedding"] do
        nil -> nil
        [] -> nil
        vec -> "[#{Enum.join(vec, ",")}]"
      end

    row = %{
      chunk_id: chunk["chunk_id"],
      job_id: chunk["job_id"],
      chunk_type: chunk["chunk_type"] || "observation",
      status: chunk["status"],
      gap_reason: chunk["gap_reason"],
      step_range_min: get_in(chunk, ["step_range", Access.at(0)]),
      step_range_max: get_in(chunk, ["step_range", Access.at(1)]),
      tools: chunk["tools"] || [],
      failure_classes: chunk["failure_classes"] || [],
      summary: chunk["summary"] || "",
      cut_at: cut_at,
      valid_from: cut_at,
      valid_until: nil,
      confidence: 1.0,
      consolidation_version: @consolidation_version,
      turn_count: length(chunk["turns"] || []),
      embedding: embedding
    }

    {:ok, row}
  end

  defp maybe_filter_job(q, nil), do: q
  defp maybe_filter_job(q, job_id), do: where(q, [c], c.job_id == ^job_id)

  defp maybe_filter_tool(q, nil), do: q
  defp maybe_filter_tool(q, tool), do: where(q, [c], ^tool in c.tools)

  defp maybe_filter_failure_class(q, nil), do: q
  defp maybe_filter_failure_class(q, fc), do: where(q, [c], ^to_string(fc) in c.failure_classes)

  defp maybe_filter_chunk_type(q, nil), do: q
  defp maybe_filter_chunk_type(q, type), do: where(q, [c], c.chunk_type == ^type)

  defp maybe_filter_since(q, nil), do: q
  defp maybe_filter_since(q, since), do: where(q, [c], c.valid_from >= ^since)

  defp maybe_rank_text(q, nil), do: order_by(q, [c], desc: c.valid_from)

  defp maybe_rank_text(q, text) do
    from(c in q,
      where: fragment("? @@ plainto_tsquery('english', ?)", c.summary_tsv, ^text),
      order_by: [
        desc: fragment("ts_rank(?, plainto_tsquery('english', ?))", c.summary_tsv, ^text)
      ]
    )
  end
end
