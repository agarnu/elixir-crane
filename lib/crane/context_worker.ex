# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ContextWorker do
  @moduledoc """
  Consolidation worker that moves a job's context from history chunks into the indexed store.
  A promote request runs in a background task that first attempts lesson extraction, then
  embeds each chunk summary, ingests it into the context index, and builds edges between
  entries. It appends progress events to the job's event log, records success or failure
  outcomes with the expertise directory, labels training data, and records open problems or
  resolutions in the actor notebook. Most step failures are logged without aborting the
  remaining steps.
  - promote/1 queues promotion for a job id asynchronously
  - extract_lesson/1 runs trajectory extraction when lessons are enabled and returns :disabled
    otherwise
  - A chunk whose embedding fails is still ingested, without a vector
  """

  use GenServer
  require Logger

  alias Crane.{
    ContextHistory,
    ContextIndex,
    EmbeddingServer,
    EventLog,
    ExpertiseDirectoryServer,
    TrajectoryExtractor
  }

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @spec promote(String.t()) :: :ok
  def promote(job_id) do
    GenServer.cast(__MODULE__, {:promote, job_id})
  end

  @impl true
  def init(:ok) do
    Logger.info("[ctx_worker] started — Layer 2 → Layer 3 consolidation worker")
    {:ok, %{}}
  end

  @impl true
  def handle_cast({:promote, job_id}, state) do
    Logger.info("[ctx_worker] promoting Layer 2 → Layer 3 for #{job_id}")
    Crane.Background.start(:promotion, fn -> run_promotion(job_id) end)
    {:noreply, state}
  end

  @doc false
  def extract_lesson(job_id) do
    if Crane.Lessons.enabled?() do
      case TrajectoryExtractor.extract(job_id) do
        {:ok, principle} ->
          EventLog.append("job:#{job_id}", "reflexion_extracted", %{
            principle_id: principle.principle_id,
            principle: principle.principle,
            score: principle.score,
            triples_count: length(principle.triples)
          })

          note_actor_notebook(job_id, principle)
          {:ok, principle}

        {:error, reason} = error ->
          Logger.debug(
            "[ctx_worker] reflexion extraction skipped for #{job_id}: #{inspect(reason)}"
          )

          error
      end
    else
      :disabled
    end
  end

  defp run_promotion(job_id) do
    extract_lesson(job_id)

    chunks = ContextHistory.read_all_chunks(job_id)

    if chunks == [] do
      Logger.debug("[ctx_worker] no Layer 2 chunks for #{job_id} — skipping")
    else
      results =
        Enum.map(chunks, fn chunk ->
          chunk_with_embedding =
            case EmbeddingServer.embed_document(chunk["summary"] || "") do
              {:ok, vec} ->
                Map.put(chunk, "embedding", vec)

              {:error, reason} ->
                Logger.debug(
                  "[ctx_worker] embedding unavailable for #{chunk["chunk_id"]}: #{inspect(reason)}"
                )

                chunk
            end

          case ContextIndex.ingest(chunk_with_embedding) do
            {:ok, chunk_id} ->
              ContextIndex.build_edges(chunk_id)
              {:ok, chunk_id}

            {:error, reason} ->
              Logger.warning(
                "[ctx_worker] failed to ingest #{chunk["chunk_id"]}: #{inspect(reason)}"
              )

              {:error, reason}
          end
        end)

      ok_count = Enum.count(results, &match?({:ok, _}, &1))
      err_count = Enum.count(results, &match?({:error, _}, &1))

      EventLog.append("job:#{job_id}", "layer3_promoted", %{
        chunks_promoted: ok_count,
        chunks_failed: err_count,
        total_indexed: ContextIndex.count(job_id)
      })

      Logger.info("[ctx_worker] #{job_id}: #{ok_count} chunks promoted, #{err_count} failed")

      if ok_count > 0,
        do:
          ExpertiseDirectoryServer.record_outcome(
            "context-worker",
            "layer2-to-layer3-promotion",
            :success
          )

      if err_count > 0,
        do:
          ExpertiseDirectoryServer.record_outcome(
            "context-worker",
            "layer2-to-layer3-promotion",
            :failure
          )
    end

    case TrajectoryExtractor.label_training_data(job_id) do
      {:ok, count} ->
        EventLog.append("job:#{job_id}", "training_data_labeled", %{example_count: count})

      {:error, reason} ->
        Logger.debug("[ctx_worker] training labeling skipped for #{job_id}: #{inspect(reason)}")
    end
  rescue
    e ->
      Logger.error("[ctx_worker] promotion crashed for #{job_id}: #{Exception.message(e)}")

      ExpertiseDirectoryServer.record_outcome(
        "context-worker",
        "layer2-to-layer3-promotion",
        :failure
      )
  end

  defp note_actor_notebook(job_id, principle) do
    case Crane.ActorNotebook.note_job_outcome(job_id, principle) do
      {:noted, entry} ->
        Logger.info(
          "[ctx_worker] #{job_id} notebook: open problem #{entry["id"]} recorded for #{entry["by"] || "?"}"
        )

        EventLog.append("job:#{job_id}", "notebook_problem_noted", %{
          id: entry["id"],
          kind: entry["kind"]
        })

      {:resolved, entry} ->
        Logger.info("[ctx_worker] #{job_id} notebook: problem #{entry["id"]} resolved")

        EventLog.append("job:#{job_id}", "notebook_problem_resolved", %{
          id: entry["id"],
          kind: entry["kind"]
        })

      _ ->
        :ok
    end
  rescue
    e ->
      Logger.warning(
        "[ctx_worker] #{job_id} notebook note failed (non-fatal): #{Exception.message(e)}"
      )
  catch
    kind, reason ->
      Logger.warning(
        "[ctx_worker] #{job_id} notebook note failed (non-fatal): #{inspect({kind, reason})}"
      )
  end
end
