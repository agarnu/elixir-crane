# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ReflexionBridge.Evidence do
  @moduledoc """
  Builds the evidence summary that the reflexion bridge uses to judge how well each principle
  has performed. It reads job facts from the event store, or from an injected job_facts
  option, takes credit history for jobs since a cutoff, and sets aside halted jobs. Each
  remaining job is attributed to an actor and mapped to the principle ids it cited, and
  per-principle use and success counts are tallied overall and per actor. The result also
  carries a smoothed baseline success rate computed across all counted uses.
  - build/1 returns {:ok, summary} or {:error, reason}, where the error covers job facts that
    cannot be loaded.
  - :since sets the start of the window; by default every recorded job counts.
  - :history_dir is passed to the credit history lookup.
  - :job_facts, when given as a map, replaces the database query for job facts.
  """

  require Logger

  alias Crane.{Repo, TrajectoryExtractor}

  @type actor_counts :: %{uses: non_neg_integer(), successes: non_neg_integer()}
  @type principle_evidence :: %{
          uses: non_neg_integer(),
          successes: non_neg_integer(),
          by_actor: %{(String.t() | nil) => actor_counts()},
          jobs: [String.t()]
        }
  @type t :: %{
          baseline: float(),
          principles: %{String.t() => principle_evidence()},
          jobs: non_neg_integer(),
          halted_excluded: non_neg_integer(),
          attributed_jobs: non_neg_integer(),
          uses: non_neg_integer(),
          successes: non_neg_integer(),
          since: String.t()
        }

  @spec build(keyword()) :: {:ok, t()} | {:error, term()}
  def build(opts \\ []) do
    since = Keyword.get(opts, :since, TrajectoryExtractor.history_since())

    with {:ok, facts} <- job_facts(opts, since) do
      jobs =
        TrajectoryExtractor.credit_history(
          history_dir: Keyword.get(opts, :history_dir),
          since: since,
          causes: Map.new(facts, fn {job, f} -> {job, f.cause} end)
        )

      minted = minted_actors()
      resolve = TrajectoryExtractor.counter_row_resolver()
      {halted, counted} = Enum.split_with(jobs, &(&1.halt != nil))

      counted =
        Enum.map(counted, fn j ->
          actor = get_in(facts, [j.job_id, :actor_id]) || Map.get(minted, j.job_id)
          ids = j.sources |> Enum.map(resolve) |> Enum.reject(&is_nil/1) |> Enum.uniq()
          Map.merge(j, %{actor_id: actor, ids: ids})
        end)

      principles = Enum.reduce(counted, %{}, &add_job/2)
      uses = principles |> Map.values() |> Enum.map(& &1.uses) |> Enum.sum()
      successes = principles |> Map.values() |> Enum.map(& &1.successes) |> Enum.sum()

      {:ok,
       %{
         baseline: (successes + 1) / (uses + 2),
         principles: principles,
         jobs: length(counted),
         halted_excluded: length(halted),
         attributed_jobs: Enum.count(counted, &is_binary(&1.actor_id)),
         uses: uses,
         successes: successes,
         since: since
       }}
    end
  end

  defp add_job(job, acc) do
    s = if job.success, do: 1, else: 0

    Enum.reduce(job.ids, acc, fn id, acc ->
      Map.update(
        acc,
        id,
        %{
          uses: 1,
          successes: s,
          by_actor: %{job.actor_id => %{uses: 1, successes: s}},
          jobs: [job.job_id]
        },
        fn e ->
          %{
            e
            | uses: e.uses + 1,
              successes: e.successes + s,
              by_actor:
                Map.update(e.by_actor, job.actor_id, %{uses: 1, successes: s}, fn a ->
                  %{uses: a.uses + 1, successes: a.successes + s}
                end),
              jobs: [job.job_id | e.jobs]
          }
        end
      )
    end)
  end

  defp minted_actors do
    (TrajectoryExtractor.list_all() ++ TrajectoryExtractor.list_retracted())
    |> Enum.flat_map(fn r ->
      actor = r["actor_id"]

      if is_binary(actor) and actor != "",
        do: Enum.map([r["source_job"] | r["merged_source_jobs"] || []], &{&1, actor}),
        else: []
    end)
    |> Enum.reject(fn {job, _} -> is_nil(job) end)
    |> Map.new()
  end

  defp job_facts(opts, since) do
    case Keyword.fetch(opts, :job_facts) do
      {:ok, facts} when is_map(facts) -> {:ok, facts}
      :error -> query_job_facts(since)
    end
  end

  defp query_job_facts(since) do
    sql = """
    SELECT substring(s.stream_uuid from 5), e.event_type, e.data->>'actor_id',
           e.data->>'evidence', e.data->>'evidence_cause'
    FROM eventstore.events e
    JOIN eventstore.stream_events se ON se.event_id = e.event_id
    JOIN eventstore.streams s ON s.stream_id = se.stream_id
    WHERE s.stream_uuid LIKE 'job:%'
      AND e.created_at >= $1::text::timestamptz
      AND (e.event_type IN ('job_asked', 'notebook_injected')
           OR (e.event_type = 'done' AND e.data ? 'evidence'))
    ORDER BY e.created_at
    """

    case Repo.query(sql, [since]) do
      {:ok, %{rows: rows}} -> {:ok, Enum.reduce(rows, %{}, &fold_fact/2)}
      {:error, reason} -> {:error, {:job_facts_unavailable, reason}}
    end
  rescue
    e -> {:error, {:job_facts_unavailable, Exception.message(e)}}
  catch
    :exit, reason -> {:error, {:job_facts_unavailable, reason}}
  end

  @doc false
  def fold_fact([job, type, actor, evidence, cause], acc) do
    f = Map.get(acc, job, %{actor_id: nil, actor_from: nil, cause: nil})

    f =
      case type do
        "job_asked" when is_binary(actor) and actor != "" ->
          %{f | actor_id: actor, actor_from: :job_asked}

        "notebook_injected"
        when is_binary(actor) and actor != "" and f.actor_from != :job_asked ->
          %{f | actor_id: actor, actor_from: :notebook_injected}

        "done" ->
          %{f | cause: if(evidence == "none", do: cause_atom(cause))}

        _ ->
          f
      end

    Map.put(acc, job, f)
  end

  defp cause_atom("behavioral"), do: :behavioral
  defp cause_atom("structural"), do: :structural
  defp cause_atom(_), do: nil
end
